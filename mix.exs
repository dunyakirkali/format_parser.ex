defmodule FormatParser.Mixfile do
  use Mix.Project

  def project do
    [
      app: :format_parser,
      version: "2.21.0",
      elixir: "~> 1.4",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      package: package(),
      docs: [
        extras: [
          "docs/testing.md",
          "docs/svg-metadata.md",
          "docs/xcf-metadata.md",
          "docs/jxl-metadata.md",
          "docs/wav-metadata.md",
          "docs/flac-metadata.md",
          "docs/ogg-metadata.md",
          "docs/mp3-metadata.md",
          "docs/aiff-metadata.md",
          "docs/aac-metadata.md",
          "docs/m4a-metadata.md",
          "docs/midi-metadata.md",
          "docs/mp4-mov-metadata.md",
          "docs/matroska-webm-metadata.md",
          "docs/avi-metadata.md",
          "docs/wmv-asf-metadata.md",
          "docs/flv-metadata.md",
          "docs/pdf-metadata.md",
          "docs/docx-metadata.md",
          "docs/xlsx-metadata.md",
          "docs/pptx-metadata.md",
          "docs/epub-metadata.md",
          "docs/odt-metadata.md",
          "docs/ods-metadata.md",
          "docs/odp-metadata.md",
          "docs/odf-formula-metadata.md",
          "docs/rtf-metadata.md",
          "docs/doc-metadata.md",
          "docs/ttf-metadata.md",
          "docs/otf-metadata.md",
          "docs/woff-metadata.md",
          "docs/woff2-metadata.md",
          "docs/fon-metadata.md",
          "docs/zip-metadata.md",
          "docs/rar-metadata.md",
          "docs/7z-metadata.md",
          "docs/gzip-metadata.md",
          "docs/bzip2-metadata.md",
          "docs/xz-metadata.md",
          "docs/tar-metadata.md",
          "docs/iso-metadata.md",
          "docs/zstd-metadata.md",
          "docs/parquet-metadata.md",
          "docs/sqlite-metadata.md",
          "docs/duckdb-metadata.md",
          "docs/arrow-ipc-metadata.md",
          "docs/feather-metadata.md",
          "docs/exr-metadata.md",
          "docs/heif-avif-metadata.md",
          "docs/ico-cur-metadata.md",
          "docs/mobi-metadata.md",
          "docs/dds-metadata.md",
          "docs/bmp-metadata.md",
          "docs/png-metadata.md",
          "docs/jpeg-metadata.md",
          "docs/jbig2-metadata.md",
          "docs/tiff-metadata.md",
          "docs/psd-metadata.md",
          "docs/gif-metadata.md",
          "docs/webp-metadata.md"
        ]
      ],
      description: description(),
      test_coverage: [tool: ExCoveralls],
      preferred_cli_env: [coveralls: :test],
      aliases: aliases()
    ]
  end

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      extra_applications: [:logger, :crypto]
    ]
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      {:excoveralls, "~> 0.18.5", only: :test},
      {:ex_doc, "~> 0.34", only: :dev},
      {:credo, "~> 1.7.11", only: [:dev, :test], runtime: false},
      {:doctor, "~> 0.23.0", only: :dev},
      {:dialyxir, "~> 1.4.5", only: [:dev], runtime: false}
    ]
  end

  # Package Information
  defp package do
    [
      files: ["test", "lib", "docs", "mix.exs", "README.md", "LICENSE*"],
      maintainers: ["Dunya Kirkali", "Onur Kucukkece"],
      licenses: ["Apache-2.0"],
      links: %{"GitHub" => "https://github.com/dunyakirkali/format_parser.ex"}
    ]
  end

  # Package description
  defp description do
    """
    File format detection and metadata extraction for Elixir.
    """
  end

  defp aliases do
    [
      code_quality: ["credo --strict", "dialyzer", "doctor"]
    ]
  end
end
