defmodule FormatParser.ASFTest do
  use ExUnit.Case, async: true

  alias FormatParser.Video

  @header "75B22630-668E-11CF-A6D9-00AA0062CE6C"
  @data "75B22636-668E-11CF-A6D9-00AA0062CE6C"
  @properties "8CABDCA1-A947-11CF-8EE4-00C00C205365"
  @stream "B7DC0791-A9B7-11CF-8EE6-00C00C205365"
  @extended "14E6A5CB-C672-4332-8399-A96952065B5A"
  @extension "5FBF03B5-A92E-11CF-8EE3-00C00C205365"
  @video "BC19EFC0-5B4D-11CF-A8FD-00805F5C442B"
  @audio "F8699E40-5B4D-11CF-A8FD-00805F5C442B"
  @none "20FB5700-5B55-11CF-A8FD-00805F5C442B"
  @content "75B22633-668E-11CF-A6D9-00AA0062CE6C"
  @descriptors "D2D0A440-E307-11D2-97F0-00A0C95EA850"
  @library "44231C94-9498-49D1-A141-1D134E457054"
  @metadata "C5F8CBEA-5BAF-4877-8467-AA8C44FA4CCA"
  @languages "7C4346A9-EFE0-4BFC-B229-393EDE415C85"
  @simple "33000890-E5B1-11CF-89F4-00A0C90349CB"
  @index "D6E229D3-35DA-11D1-9034-00A0C90349BE"
  @media_index "FEB103F8-12AD-4C64-840F-2A1D2F7AD48C"
  @timecode_index "3CB73FD0-0C4A-4803-953D-EDF7B6228F0C"
  @index_parameters "D6E229DF-35DA-11D1-9034-00A0C90349BE"
  @padding "1806D474-CADF-4509-A4BA-9AABCB96AAE8"

  test "existing WMV retains format and exposes independently observed header metadata" do
    assert %Video{format: :wmv, width_px: 480, height_px: 270, intrinsics: m} =
             FormatParser.parse(File.read!("priv/test.wmv"))

    assert m.complete and m.metadata_complete
    assert m.duration_seconds == 30.55
    assert m.file_properties.declared_packet_count == 367
    assert m.file_properties.preroll_ms == 3100
    assert m.file_properties.creation_date_utc == ~U[1970-01-01 00:00:00.000000Z]

    assert [
             %{
               type: :video,
               pixel_aspect_ratio: {1, 1},
               format: %{bitmap_info: %{compression_fourcc: "WMV2"}}
             },
             %{
               type: :audio,
               format: %{codec: :wmav2, sample_rate_hz: 48_000, channels: 2, byte_rate: 16_000},
               error_correction: %{kind: :audio_spread, virtual_packet_length: 682}
             }
           ] = m.streams

    assert m.data_object.packet_data_available_size == 367 * 3200

    assert [
             %{
               kind: :simple_index,
               value: %{declared_count: 35, complete: true, time_interval_100ns: 10_000_000}
             }
           ] = m.indexes

    assert [%{name: "wmv2"}, %{name: "Windows Media Audio V8"}] = m.codecs.records
    assert Enum.any?(m.tags, &(&1.name == "WM/EncodingSettings" and &1.value == "Lavf57.19.100"))
    refute m.encrypted
  end

  test "original silent WMV2/WMA2 fixture matches ffprobe stream duration and tags" do
    assert %Video{format: :wmv, width_px: 64, height_px: 48, intrinsics: m} =
             FormatParser.parse(File.read!("priv/test-generated-wmv2.wmv"))

    assert m.duration_seconds == 0.546
    assert m.content_description.title == "Synthetic cyan"
    assert m.content_description.author == "Test author"
    assert Enum.any?(m.tags, &(&1.name == "Description" and &1.value == "Silent fixture"))

    assert [
             %{format: %{bitmap_info: %{compression_fourcc: "WMV2", bits_per_pixel: 24}}},
             %{format: %{codec: :wmav2, channels: 1, sample_rate_hz: 44_100, byte_rate: 8000}}
           ] = m.streams

    assert m.data_object.declared_packet_count == 2
    assert m.complete
  end

  test "audio-only ASF preserves prior WMV classification without inventing dimensions" do
    assert %Video{format: :wmv, width_px: nil, height_px: nil, intrinsics: m} =
             FormatParser.parse(File.read!("priv/test-generated-wmav1.asf"))

    assert m.duration_seconds == 0.256
    assert m.content_description.title == "Synthetic silence"

    assert [
             %{
               type: :audio,
               format: %{codec: :wmav1, sample_rate_hz: 32_000, channels: 1, byte_rate: 6000}
             }
           ] = m.streams

    assert m.primary_video_stream == nil
  end

  test "header extension attributes, hidden stream, language, priority and bitrate" do
    language = wide("en-US")
    name = wide("Video name")
    payload = guid("12345678-9ABC-DEF0-1234-56789ABCDEF0")

    props =
      extended(5, 400_000, 1, 1) <>
        <<0::little-16, byte_size(name)::little-16, name::binary, payload::binary, 8::little-16,
          2::little-32, 1, 2>> <> stream(@video, 5, video_format(100, 50))

    extension =
      extension([
        object(@languages, <<1::little-16, byte_size(language), language::binary>>),
        object(@extended, props),
        object(
          "D4FED15B-88D3-454F-81F0-ED5C45999E24",
          <<1::little-16, 5::little-16, 1::little-16>>
        )
      ])

    bitrate =
      object(
        "7BF875CE-468D-11D1-8D82-006097C9A2B2",
        <<1::little-16, 5::little-16, 1000::little-32>>
      )

    assert %Video{width_px: 100, height_px: 50, intrinsics: m} =
             FormatParser.parse(document([properties(0), extension, bitrate]))

    assert [
             %{
               number: 5,
               hidden: true,
               language: "en-US",
               average_bitrate: 1000,
               priority: %{mandatory: true},
               extended: %{
                 average_frame_rate: 25.0,
                 reliable: true,
                 names: %{records: [%{name: "Video name"}]},
                 payload_extensions: %{
                   records: [
                     %{
                       guid: "12345678-9ABC-DEF0-1234-56789ABCDEF0",
                       size: 8,
                       information: %{prefix: <<1, 2>>}
                     }
                   ]
                 }
               }
             }
           ] = m.streams

    assert m.primary_video_stream == 5
    assert m.metadata_complete
  end

  test "explicit audio and still-image ASF streams retain format-specific metadata" do
    wav =
      <<0xFFFE::little-16, 2::little-16, 48_000::little-32, 192_000::little-32, 4::little-16,
        16::little-16, 22::little-16, 16::little-16, 3::little-32, 1::little-32, 0, 0, 0x10, 0,
        0x80, 0, 0, 0xAA, 0, 0x38, 0x9B, 0x71>>

    audio = stream(@audio, 2, wav)

    image =
      stream("B61BE100-5B4E-11CF-A8FD-00805F5C442B", 3, <<200::little-32, 100::little-32, 0::32>>)

    assert %Video{
             width_px: 200,
             height_px: 100,
             intrinsics: %{
               primary_video_stream: 3,
               streams: [
                 %{
                   type: :audio,
                   format: %{codec: :pcm, channel_mask: 3, valid_bits_per_sample: 16}
                 },
                 %{type: :jfif, format: %{width_px: 200, height_px: 100}}
               ]
             }
           } = FormatParser.parse(document([audio, image]))
  end

  test "typed repeated scoped descriptors include Unicode, GUID, bool, integers, and cover descriptors without media bytes" do
    title = wide("Dünya")
    content = object(@content, <<byte_size(title)::little-16, 0::64, title::binary>>)
    mime = wide("image/png")
    description = wide("Cover")
    picture = <<3, 5::little-32, mime::binary, description::binary, 1, 2, 3, 4, 5>>

    ext =
      object(
        @descriptors,
        <<4::little-16, descriptor("flag", 2, <<1::little-32>>)::binary,
          descriptor("number", 4, <<0x100000000::little-64>>)::binary,
          descriptor("WM/Picture", 1, picture)::binary,
          descriptor("invalid", 0, <<0xD800::little-16>>)::binary>>
      )

    id = guid("12345678-9ABC-DEF0-1234-56789ABCDEF0")

    lib =
      object(
        @library,
        <<3::little-16, scoped("repeated", 5, 1, 2, <<12::little-16>>)::binary,
          scoped("repeated", 5, 1, 2, <<13::little-16>>)::binary,
          scoped("id", 6, 1, 2, id)::binary>>
      )

    metadata =
      object(@metadata, <<1::little-16, scoped("enabled", 2, 0, 2, <<0::little-16>>)::binary>>)

    assert %Video{intrinsics: m} =
             FormatParser.parse(document([content, ext, extension([lib, metadata])]))

    assert m.content_description.title == "Dünya"

    assert [
             %{name: "flag", value: true},
             %{name: "number", value: 0x100000000},
             %{
               name: "WM/Picture",
               value: %{
                 mime_type: "image/png",
                 description: "Cover",
                 image_size: 5,
                 complete: true
               }
             },
             %{name: "invalid", value: nil},
             %{name: "repeated", language_index: 1, stream_number: 2, value: 12},
             %{name: "repeated", value: 13},
             %{name: "id", value: "12345678-9ABC-DEF0-1234-56789ABCDEF0"},
             %{name: "enabled", stream_number: 2, value: false}
           ] = m.tags

    refute Map.has_key?(Enum.at(m.tags, 2).value, :raw)
  end

  test "typed markers, scripts, encryption flags and branding stay inert" do
    marker_text = wide("Chapter 1")

    markers =
      object(
        "F487CD01-A951-11CF-8EE6-00C00C205365",
        <<0::128, 1::little-32, 0::16, 0::16, 123::little-64, 10_000_000::little-64,
          12 + byte_size(marker_text)::little-16, 1000::little-32, 0::32,
          div(byte_size(marker_text), 2)::little-32, marker_text::binary>>
      )

    typ = wide("URL")
    command = wide("https://example.invalid/")

    script =
      object(
        "1EFB1A30-0B62-11D0-A39B-00A0C90348F6",
        <<0::128, 1::little-16, 1::little-16, div(byte_size(typ), 2)::little-16, typ::binary,
          1500::little-32, 0::little-16, div(byte_size(command), 2)::little-16, command::binary>>
      )

    encryption = object("298AE614-2622-4C17-B935-DAE07EE9289C", <<1, 2, 3>>)
    assert %Video{intrinsics: m} = FormatParser.parse(document([markers, script, encryption]))

    assert [%{offset: 123, presentation_time_100ns: 10_000_000, description: "Chapter 1"}] =
             m.markers.records

    assert m.script_commands.types.records == ["URL"]

    assert [%{presentation_time_ms: 1500, type_index: 0, command: "https://example.invalid/"}] =
             m.script_commands.commands.records

    assert m.encrypted

    assert %{value: %{protected: true, size: 3}} =
             Enum.find(hd(m.objects).children, &(&1.kind == :extended_content_encryption))
  end

  test "simple and multi-block presentation, media and timecode indexes stay bounded and expose declared offsets" do
    simple =
      object(
        @simple,
        <<0::128, 10_000_000::little-64, 1::little-32, 1::little-32, 2::little-32, 1::little-16>>
      )

    spec = <<1::little-16, 3::little-16>>
    block = <<2::little-32, 0x100000000::little-64, 10::little-32, 0xFFFFFFFF::little-32>>

    index =
      object(@index, <<1000::little-32, 1::little-16, 1::little-32, spec::binary, block::binary>>)

    media =
      object(
        @media_index,
        <<1::little-32, 1::little-16, 1::little-32, spec::binary, block::binary>>
      )

    time =
      object(
        @timecode_index,
        <<1::little-32, 1::little-16, 1::little-32, spec::binary, 1::little-32, 4::little-16,
          12::little-64, 0x01020304::little-32, 50::little-32>>
      )

    params = object(@index_parameters, <<1000::little-32, 1::little-16, spec::binary>>)
    file = document([extension([params])]) <> simple <> index <> media <> time
    assert %Video{intrinsics: m} = FormatParser.parse(file)

    assert [
             %{kind: :index_parameters, value: %{specifiers: [%{stream_number: 1, type: 3}]}},
             %{kind: :simple_index, value: %{records: [%{packet_number: 2, packet_count: 1}]}},
             %{
               kind: :index,
               value: %{
                 blocks: [
                   %{
                     block_positions: [0x100000000],
                     records: [%{offsets: [10]}, %{offsets: [nil]}]
                   }
                 ]
               }
             },
             %{kind: :media_object_index, value: %{interval_unit: :media_objects}},
             %{
               kind: :timecode_index,
               value: %{
                 blocks: [%{timecode_range: 4, records: [%{timecode: 0x01020304, offsets: [50]}]}]
               }
             }
           ] = m.indexes

    assert m.complete and m.metadata_complete
  end

  test "broadcast unknown data size has no fabricated play duration, still reads data header" do
    header = header([properties(1)])
    file = header <> guid(@data) <> <<0::little-64, 0::128, 0::64, 1, 1, 1, 2, 3>>

    assert %Video{
             intrinsics: %{
               duration_seconds: nil,
               file_properties: %{broadcast: true},
               data_object: %{declared_object_size: 0, packet_data_available_size: 3},
               complete: false
             }
           } = FormatParser.parse(file)
  end

  test "hostile lengths, object counts, tag and index limits and incomplete real prefixes" do
    valid = File.read!("priv/test-generated-wmv2.wmv")

    for n <- 4..byte_size(valid)//13 do
      assert %Video{format: :wmv} = FormatParser.parse(binary_part(valid, 0, n))
    end

    <<first::binary-size(4), _::binary>> = guid(@header)
    assert {:error, "Unknown"} = FormatParser.parse(first <> <<0::96, 0::64>>)

    assert %Video{intrinsics: %{complete: false}} =
             FormatParser.parse(guid(@header) <> <<0xFFFFFFFFFFFFFFFF::little-64>>)

    assert %Video{intrinsics: %{complete: false}} =
             FormatParser.parse(guid(@header) <> <<24::little-64>>)

    many = List.duplicate(object(@padding, <<>>), 4097)
    assert %Video{intrinsics: %{complete: false}} = FormatParser.parse(document(many))

    huge =
      object(
        @descriptors,
        <<1::little-16, descriptor("large", 1, :binary.copy(<<42>>, 8000))::binary>>
      )

    simple =
      object(
        @simple,
        <<0::128, 1::little-64, 1::little-32, 0xFFFFFFFF::little-32, 1::little-32, 1::little-16>>
      )

    assert %Video{
             intrinsics: %{
               metadata_complete: false,
               tags: [%{value: %{size: 8000, prefix: prefix}}],
               indexes: [%{value: %{available_count: 1, complete: false}}]
             }
           } = FormatParser.parse(document([huge]) <> simple)

    assert byte_size(prefix) == 4096
    wrong = object(@extension, <<0::128, 6::little-16, 0xFFFFFFFF::little-32, 0>>)
    assert %Video{intrinsics: %{complete: false}} = FormatParser.parse(document([wrong]))
  end

  defp guid(string) do
    <<a::32, b::16, c::16, tail::binary>> = string |> String.replace("-", "") |> Base.decode16!()
    <<a::little-32, b::little-16, c::little-16, tail::binary>>
  end

  defp object(id, data), do: guid(id) <> <<byte_size(data) + 24::little-64>> <> data

  defp header(objects),
    do:
      object(@header, <<length(objects)::little-32, 1, 2, IO.iodata_to_binary(objects)::binary>>)

  defp document(objects), do: header(objects) <> object(@data, <<0::128, 0::64, 1, 1>>)

  defp extension(objects) do
    data = IO.iodata_to_binary(objects)
    object(@extension, <<0::128, 6::little-16, byte_size(data)::little-32, data::binary>>)
  end

  defp properties(flags),
    do:
      object(
        @properties,
        <<0::128, 0::64, 0::64, 0::64, 40_000_000::little-64, 10_000_000::little-64,
          3000::little-64, flags::little-32, 3200::little-32, 3200::little-32, 1000::little-32>>
      )

  defp wide(s), do: :unicode.characters_to_binary(s, :utf8, {:utf16, :little}) <> <<0, 0>>

  defp descriptor(name, type, value) do
    name = wide(name)

    <<byte_size(name)::little-16, name::binary, type::little-16, byte_size(value)::little-16,
      value::binary>>
  end

  defp scoped(name, type, lang, stream, value) do
    name = wide(name)

    <<lang::little-16, stream::little-16, byte_size(name)::little-16, type::little-16,
      byte_size(value)::little-32, name::binary, value::binary>>
  end

  defp extended(number, average, names, extensions),
    do:
      <<0::128, 1000::little-32, 100::little-32, 0::32, 1000::little-32, 100::little-32, 0::32,
        100::little-32, 3::little-32, number::little-16, 0::16, average::little-64,
        names::little-16, extensions::little-16>>

  defp stream(type, number, format),
    do:
      object(
        @stream,
        <<guid(type)::binary, guid(@none)::binary, 0::64, byte_size(format)::little-32, 0::32,
          number::little-16, 0::32, format::binary>>
      )

  defp video_format(w, h),
    do:
      <<w::little-32, h::little-32, 2, 40::little-16, 40::little-32, w::little-signed-32,
        h::little-signed-32, 1::little-16, 24::little-16, "WMV2", 0::160>>
end
