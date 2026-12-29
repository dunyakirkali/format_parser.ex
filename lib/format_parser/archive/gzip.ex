defmodule FormatParser.Archive.Gzip do
  @moduledoc """
  Bounded single and concatenated Gzip member inventory. A structural Deflate
  scan locates each trailer without returning any expanded file contents.
  """
  import Bitwise
  alias FormatParser.Archive
  alias FormatParser.Archive.{DeflateScan, GzipHeader, GzipVerify, ZIPFields}

  @max_input 64 * 1024 * 1024
  @max_headers 4 * 1024 * 1024
  @max_members 8192
  @max_symbols 2_000_000
  @max_verified 16 * 1024 * 1024
  @max_extras 16_384
  @bgzf_eof <<0x1F, 0x8B, 8, 4, 0::32, 0, 255, 6, 0, "BC", 2, 0, 27, 0, 3, 0, 0::64>>

  @doc "Reads Gzip metadata from the supplied bytes, without extracting anything."
  @spec parse(binary()) :: Archive.t()
  def parse(bytes) do
    size = min(byte_size(bytes), @max_input)
    file = binary_part(bytes, 0, size)

    state = %{
      offset: 0,
      members: [],
      count: 0,
      header_bytes: 0,
      extra_count: 0,
      symbols_left: @max_symbols,
      verify_left: @max_verified,
      padding_bytes: 0,
      warnings: [],
      complete: false
    }

    state = walk(file, state)

    state =
      if size < byte_size(bytes),
        do: warn(%{state | complete: false}, :gzip_input_limit),
        else: state

    members = Enum.reverse(state.members)
    finished = Enum.filter(members, &Map.get(&1, :trailer_present, false))
    {bgzf, bgzf_warning} = bgzf_summary(finished, state.complete)
    warnings = Enum.uniq(Enum.reverse(state.warnings) ++ bgzf_warning)

    %Archive{
      format: :gz,
      intrinsics: %{
        members: members,
        statistics: stats(members, finished),
        complete: state.complete,
        integrity_verified: state.complete and verified?(finished),
        bgzf: bgzf,
        padding_bytes: state.padding_bytes,
        unparsed_bytes: byte_size(bytes) - state.offset,
        warnings: warnings,
        payload_extracted: false
      }
    }
  end

  defp walk(file, state) do
    bytes = binary_part(file, state.offset, byte_size(file) - state.offset)
    {padding, rest} = padding(bytes, 0)

    state = %{
      state
      | offset: state.offset + padding,
        padding_bytes: state.padding_bytes + padding
    }

    next(file, state, rest)
  end

  defp next(_, state, <<>>), do: %{state | complete: true}

  defp next(_, %{count: count} = state, _) when count >= @max_members,
    do: warn(state, :gzip_member_limit)

  defp next(_, %{header_bytes: bytes} = state, _) when bytes >= @max_headers,
    do: warn(state, :gzip_header_budget)

  defp next(_, %{symbols_left: left} = state, _) when left <= 0,
    do: warn(state, :gzip_deflate_work_limit)

  defp next(file, state, <<0x1F, 0x8B, _::binary>> = bytes) do
    case GzipHeader.parse(bytes, state.offset) do
      {:ok, header} -> accept_header(file, state, header)
      {:error, reason, header} -> partial(state, header, reason)
    end
  end

  defp next(_, %{count: 0} = state, _), do: warn(state, :invalid_gzip_signature)
  defp next(_, state, _), do: warn(state, :unexpected_gzip_trailing_bytes)

  defp accept_header(file, state, header) do
    extra_count = state.extra_count + length(header.extras)
    headers = state.header_bytes + header.header_size

    if headers > @max_headers or extra_count > @max_extras do
      warn(state, :gzip_metadata_budget)
    else
      scan(file, %{state | header_bytes: headers, extra_count: extra_count}, header)
    end
  end

  defp scan(file, state, header) do
    input = binary_part(file, header.data_offset, byte_size(file) - header.data_offset)

    case DeflateScan.scan(input, state.symbols_left) do
      {:ok, info} ->
        trailer(file, state, header, info)

      {:error, reason} ->
        partial(state, Map.put(header, :deflate_error, reason), :invalid_or_limited_gzip_deflate)
    end
  end

  defp trailer(file, state, header, deflate) do
    offset = header.data_offset + deflate.compressed_size

    member =
      Map.merge(header, %{
        deflate: deflate,
        compressed_size: deflate.compressed_size,
        uncompressed_size: deflate.uncompressed_size,
        trailer_offset: offset
      })

    case ZIPFields.slice(file, offset, 8) do
      <<crc::little-32, size::little-32>> -> finish(file, state, member, crc, size)
      _ -> partial(state, member, :truncated_gzip_trailer)
    end
  end

  defp finish(file, state, member, crc, size) do
    finish = member.trailer_offset + 8

    member =
      Map.merge(member, %{
        trailer_present: true,
        end_offset: finish,
        member_size: finish - member.offset,
        crc32: crc,
        isize: size,
        isize_modulo: member.uncompressed_size >= 0x100000000,
        isize_valid: band(member.uncompressed_size, 0xFFFFFFFF) == size,
        compression_ratio: ZIPFields.ratio(member.compressed_size, member.uncompressed_size)
      })

    {member, budget, verification_issues} = verify(file, member, state.verify_left)
    {member, bgzf_issues} = bgzf(file, member)
    size_issues = if member.isize_valid, do: [], else: [:invalid_gzip_isize]
    issues = size_issues ++ verification_issues ++ bgzf_issues
    member = Map.put(member, :warnings, issues)

    state = %{
      state
      | offset: finish,
        count: state.count + 1,
        members: [member | state.members],
        symbols_left: state.symbols_left - member.deflate.symbols,
        verify_left: budget
    }

    state = Enum.reduce(issues, state, &warn(&2, &1))
    walk(file, state)
  end

  defp verify(_, %{uncompressed_size: size} = member, budget) when size > budget,
    do:
      {Map.merge(member, %{crc32_valid: nil, crc32_computed: nil, verification: :output_budget}),
       budget, [:gzip_crc_verification_budget]}

  defp verify(file, member, budget) do
    compressed = ZIPFields.slice(file, member.data_offset, member.compressed_size)
    next = budget - member.uncompressed_size

    case GzipVerify.checksum(compressed, member.uncompressed_size) do
      {:ok, actual} ->
        valid = actual == member.crc32

        result =
          Map.merge(member, %{crc32_valid: valid, crc32_computed: actual, verification: :checked})

        {result, next, if(valid, do: [], else: [:invalid_gzip_data_crc])}

      :error ->
        {Map.merge(member, %{
           crc32_valid: false,
           crc32_computed: nil,
           verification: :inflate_error
         }), next, [:gzip_verification_failed]}
    end
  end

  defp bgzf(file, member) do
    extras = Enum.filter(member.extras, &(&1.id == "BC"))

    case extras do
      [] ->
        {Map.put(member, :bgzf, nil), []}

      [%{details: %{kind: :bgzf, declared_member_size: declared}}] ->
        valid = declared == member.member_size and member.uncompressed_size <= 65_536
        eof = valid and ZIPFields.slice(file, member.offset, member.member_size) == @bgzf_eof
        result = %{declared_member_size: declared, valid: valid, eof_marker: eof}
        {Map.put(member, :bgzf, result), if(valid, do: [], else: [:invalid_bgzf_extent])}

      _ ->
        {Map.put(member, :bgzf, %{valid: false, eof_marker: false}), [:invalid_bgzf_extra]}
    end
  end

  defp bgzf_summary([], _), do: {nil, []}

  defp bgzf_summary(members, complete) do
    count = Enum.count(members, &match?(%{bgzf: %{valid: true}}, &1))

    if count > 0 do
      all = count == length(members)
      eof = match?(%{bgzf: %{eof_marker: true}}, List.last(members))
      issues = if all and complete and !eof, do: [:missing_bgzf_eof_marker], else: []

      {%{
         valid_members: count,
         all_members_bgzf: all and complete,
         final_eof_marker: eof and complete
       }, issues}
    else
      {nil, []}
    end
  end

  defp stats(members, finished) do
    compressed = Enum.sum(Enum.map(finished, & &1.compressed_size))
    uncompressed = Enum.sum(Enum.map(finished, & &1.uncompressed_size))

    %{
      member_count: length(members),
      complete_members: length(finished),
      compressed_bytes: compressed,
      uncompressed_bytes: uncompressed,
      member_bytes: Enum.sum(Enum.map(finished, & &1.member_size)),
      compression_ratio: ZIPFields.ratio(compressed, uncompressed),
      crc_verified_members: Enum.count(finished, &(&1.crc32_valid == true)),
      valid_isize_members: Enum.count(finished, & &1.isize_valid)
    }
  end

  defp verified?([]), do: false

  defp verified?(members),
    do:
      Enum.all?(
        members,
        &(&1.crc32_valid == true and &1.isize_valid and &1.header_crc_valid != false)
      )

  defp partial(state, member, reason) do
    member = Map.merge(member, %{trailer_present: false, warnings: [reason]})
    warn(%{state | members: [member | state.members]}, reason)
  end

  defp padding(<<0::64, rest::binary>>, count), do: padding(rest, count + 8)
  defp padding(<<0, rest::binary>>, count), do: padding(rest, count + 1)
  defp padding(bytes, count), do: {count, bytes}

  defp warn(state, reason) do
    if reason in state.warnings or length(state.warnings) >= 128,
      do: state,
      else: %{state | warnings: [reason | state.warnings]}
  end
end
