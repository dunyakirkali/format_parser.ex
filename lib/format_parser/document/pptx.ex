defmodule FormatParser.Document.PPTX do
  @moduledoc """
  PresentationML metadata through bounded OPC ZIP/XML readers. Does not
  return slide/notes/comment text, execute macros or retrieve linked resources.
  """
  alias FormatParser.Document
  alias FormatParser.Document.{OPCOffice, PPTXSlide, PPTXStructure}

  @main_types [
    "application/vnd.openxmlformats-officedocument.presentationml.presentation.main+xml",
    "application/vnd.openxmlformats-officedocument.presentationml.slideshow.main+xml",
    "application/vnd.openxmlformats-officedocument.presentationml.template.main+xml",
    "application/vnd.ms-powerpoint.presentation.macroEnabled.main+xml",
    "application/vnd.ms-powerpoint.slideshow.macroEnabled.main+xml",
    "application/vnd.ms-powerpoint.template.macroEnabled.main+xml",
    "application/vnd.ms-powerpoint.addin.macroEnabled.main+xml"
  ]

  @doc "Recognizes a PresentationML main part from OPC root relationships and its type."
  @spec detect(map(), map()) :: binary() | nil
  def detect(zip, package), do: OPCOffice.detect(zip, package, @main_types)

  @doc "Extracts presentation, ordered slide, master/layout, and package metadata."
  @spec parse(map(), map(), binary()) :: Document.t()
  def parse(zip, package, main) do
    {common, zip} = OPCOffice.prepare(zip, package, main)
    {presentation, zip} = PPTXStructure.presentation(zip, main, common.relationships)
    {slides, zip} = PPTXSlide.read(zip, presentation.slides)
    {related, zip} = PPTXStructure.related_parts(zip, common.relationships)
    hidden_count = Enum.count(slides, &(&1.hidden == true))

    %Document{
      format: :pptx,
      intrinsics:
        Map.merge(
          OPCOffice.finish(common, zip, presentation.root_namespace, "presentationml", slides),
          %{
            presentation: Map.delete(presentation, :slides),
            slide_count: presentation.slide_count,
            hidden_slide_count: hidden_count,
            slides: slides,
            slide_size: presentation.slide_size,
            notes_size: presentation.notes_size,
            related_parts: related
          }
        )
    }
  end
end
