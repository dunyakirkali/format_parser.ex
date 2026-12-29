defmodule FormatParser.Document.ODFDocument do
  @moduledoc "Shared root metadata and final diagnostics for OpenDocument packages."
  alias FormatParser.Document.{ODFMetadata, ODFPackage, ODFSettings, ODFStyles}

  @doc "Reads root parts in order, preserving the shared ZIP budgets and warnings."
  @spec read(map(), binary(), [binary()]) :: {map(), map()}
  def read(zip, mime, extra_settings \\ []) do
    {package, zip} = ODFPackage.read(zip, mime)
    {metadata, zip} = ODFMetadata.read(zip)
    {styles, zip} = ODFStyles.read(zip)
    {settings, zip} = ODFSettings.read(zip, extra_settings)

    {%{
       mimetype: mime,
       properties: metadata,
       styles: styles,
       settings: settings,
       package: package,
       security: package.security
     }, zip}
  end

  @doc "Completes common intrinsic metadata, using the supplied content version and validity."
  @spec finish(map(), binary() | nil, boolean(), map(), map()) :: map()
  def finish(root, version, valid, zip, extra) do
    root
    |> Map.merge(%{
      version: version || root.properties.version || root.package.version,
      complete: zip.warnings == [] and valid,
      warnings: Enum.reverse(zip.warnings)
    })
    |> Map.merge(extra)
  end
end
