defmodule FormatParser.Metadata.ICC do
  @moduledoc """
  Reads the ICC profile header and tag directory. Tagged payloads are addressed
  by offset and length in the original profile, without evaluating color transforms.
  """

  @doc "Extracts the ICC header and tag directory from an assembled profile."
  @spec parse(binary()) :: {:ok, map()} | {:error, atom()}
  def parse(
        <<size::32, cmm::binary-size(4), version::32, class::binary-size(4),
          space::binary-size(4), pcs::binary-size(4), year::16, month::16, day::16, hour::16,
          minute::16, second::16, "acsp", platform::binary-size(4), flags::32,
          manufacturer::binary-size(4), model::binary-size(4), attributes::64, intent::32,
          x::signed-32, y::signed-32, z::signed-32, creator::binary-size(4), id::binary-size(16),
          _::binary-size(28), count::32, rest::binary>> = profile
      )
      when size >= 132 and size <= byte_size(profile) and count <= 4096 and
             count * 12 + 132 <= size do
    <<directory::binary-size(count * 12), _::binary>> = rest

    tags =
      for <<signature::binary-size(4), offset::32, length::32 <- directory>>,
        do: %{
          signature: signature,
          offset: offset,
          length: length,
          in_bounds: offset >= 128 and offset + length <= size
        }

    {:ok,
     %{
       size: size,
       preferred_cmm: cmm,
       version: version,
       device_class: class,
       color_space: space,
       connection_space: pcs,
       created_at: %{
         year: year,
         month: month,
         day: day,
         hour: hour,
         minute: minute,
         second: second
       },
       platform: platform,
       flags: flags,
       manufacturer: manufacturer,
       model: model,
       device_attributes: attributes,
       rendering_intent: intent,
       illuminant_xyz: {x / 65_536, y / 65_536, z / 65_536},
       creator: creator,
       profile_id: id,
       tags: tags
     }}
  end

  def parse(_), do: {:error, :invalid_icc_profile}
end
