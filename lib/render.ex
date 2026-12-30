defmodule NativeElixirPdfUtilities.Render do
  @moduledoc """
  Renders existing PDF pages to PNG images or uncompressed RGBA pixels.

  Page numbers start at one. Regions are `[left, top, right, bottom]` in points
  from the top left of the rotated crop box. Page rendering defaults to 144 DPI.
  Use one of `:width`, `:height` (in pixels) or `:dpi` to change the scale.

  The default background is white. Set `background: :transparent` or supply
  a hex colour like `"#fafafa"`. Set `annotations: false` to omit annotations
  and form widgets. Protected inputs require extraction permission. Returned
  images are unencrypted.

  With `format: :rgba`, each result is a map containing pixel dimensions and
  row-major, unpremultiplied 8-bit RGBA data starting at the top left.
  """

  alias NativeElixirPdfUtilities.{Diagnostics, FileReader, Operation}
  alias NativeElixirPdfUtilities.Pdf.Reader
  alias NativeElixirPdfUtilities.Render.Canvas

  alias NativeElixirPdfUtilities.Validators.{
    FontValidator,
    PdfValidator,
    ProtectionValidator,
    RenderValidator
  }

  @type pixels :: %{width: pos_integer(), height: pos_integer(), data: binary()}
  @type image :: binary() | pixels()
  @type result(t) :: {:ok, t} | {:error, Diagnostics.detailed_error()}
  @type option ::
          {:password, binary()}
          | {:annotations, boolean()}
          | {:format, :png | :rgba}
          | {:background, :white | :transparent | String.t()}
          | {:dpi, number()}
          | {:width | :height | :columns, pos_integer()}
          | {:region, [number()]}
          | {:pages, :all | [pos_integer() | Range.t()]}

  @doc "Renders a page from a PDF binary. Pass a region to render only that rectangle."
  @spec page(binary(), pos_integer(), [option()]) :: result(image())
  def page(pdf, number, opts \\ []), do: run(:page, pdf, number, opts)

  @doc "Reads a PDF file under the input limit and renders one page."
  @spec page_file(Path.t(), pos_integer(), [option()]) :: result(image())
  def page_file(path, number, opts \\ []) do
    case run(:page_file, path, number, opts) do
      {:error, {:resource_limit_exceeded, %{source: "page " <> _} = diagnostic}} ->
        message =
          if String.contains?(diagnostic.message, diagnostic.source),
            do: diagnostic.message,
            else: "#{diagnostic.message}; #{diagnostic.source}"

        {:error, {:resource_limit_exceeded, %{diagnostic | source: path, message: message}}}

      result ->
        Diagnostics.with_source(result, path)
    end
  end

  @doc """
  Returns `{:ok, images}` with one PNG binary per page in document order by default.

  Pass `pages: [3, 1..2]` to select pages in a specific order or `format: :rgba`
  to receive a list of pixel maps.
  """
  @spec pages(binary(), [option()]) :: result([image()])
  def pages(pdf, opts \\ []), do: run(:pages, pdf, nil, opts)

  @doc "Renders a preview directly at the target size. Defaults to 200 pixels wide."
  @spec thumbnail(binary(), pos_integer(), [option()]) :: result(image())
  def thumbnail(pdf, number, opts \\ []), do: run(:thumbnail, pdf, number, opts)

  @doc """
  Renders selected pages together on one canvas. Defaults to all pages,
  four columns and a total width of 1200 pixels.
  """
  @spec contact_sheet(binary(), [option()]) :: result(image())
  def contact_sheet(pdf, opts \\ []), do: run(:contact_sheet, pdf, nil, opts)

  defp run(operation, input, number, opts) do
    Operation.run_with_context(__MODULE__, operation, fn ->
      kind = if operation == :page_file, do: :page, else: operation

      PdfValidator.with_reader_budget(fn ->
        with {:ok, options} <- RenderValidator.options(kind, number, opts),
             {:ok, pdf} <-
               if(operation == :page_file, do: FileReader.read_input(input), else: {:ok, input}),
             {:ok, context} <- Reader.read_context(pdf, options.password),
             :ok <- ProtectionValidator.require_permission(context, :extract),
             {:ok, layouts} <- RenderValidator.layout(context, options) do
          FontValidator.with_document_memo(fn ->
            render(context, layouts, options, operation)
          end)
        end
      end)
    end)
  end

  defp render(context, layouts, options, operation) do
    Enum.reduce_while(layouts, {:ok, []}, fn layout, {:ok, images} ->
      source =
        if options.columns, do: "contact sheet", else: "page #{hd(layout.tiles).page.page_number}"

      case PdfValidator.with_reader_source(source, fn ->
             Canvas.render(context, layout, options)
           end) do
        {:ok, image} -> {:cont, {:ok, [image | images]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, images} -> {:ok, if(operation == :pages, do: Enum.reverse(images), else: hd(images))}
      error -> error
    end
  end
end
