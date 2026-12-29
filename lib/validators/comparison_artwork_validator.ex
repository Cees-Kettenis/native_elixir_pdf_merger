defmodule NativeElixirPdfUtilities.Validators.ComparisonArtworkValidator do
  @moduledoc false

  alias NativeElixirPdfUtilities.Diagnostics
  alias NativeElixirPdfUtilities.Pdf.Reader
  alias NativeElixirPdfUtilities.Validators.{PdfImageValidator, PdfValidator}

  @image_fields ~w(Width Height ColorSpace BitsPerComponent Decode ImageMask Mask SMask
                   Interpolate Intent Matte SMaskInData)

  @doc "Resolves the compositing attributes independently of PDF object numbers."
  @spec group(map(), term()) :: :none | {:ok, term()} | :unsupported
  def group(document, entry) do
    if is_nil(entry) do
      :none
    else
      with {:ok, group} <- PdfValidator.dictionary(document, entry),
           true <- PdfValidator.named?(document, group["S"], "Transparency"),
           {:ok, isolated} when is_boolean(isolated) <-
             PdfValidator.optional_entry(document, group, "I", false),
           {:ok, knockout} when is_boolean(knockout) <-
             PdfValidator.optional_entry(document, group, "K", false),
           {:ok, space} <- PdfValidator.value_signature(document, group["CS"]) do
        {:ok, {isolated, knockout, space}}
      else
        _ -> :unsupported
      end
    end
  end

  @doc false
  @spec image(map(), map(), map()) :: {:ok, map()} | {:error, Diagnostics.detailed_error()}
  def image(document, graphics, image) do
    with true <- is_integer(image.width) and image.width > 0,
         true <- is_integer(image.height) and image.height > 0,
         {:ok, source} <- PdfImageValidator.stream(document, graphics.page_ref, image),
         {:ok, space} <-
           PdfImageValidator.color_space(
             document,
             graphics.resources,
             source.dictionary["ColorSpace"]
           ),
         {:ok, samples, encoded?} <- samples(document, source),
         attributes = source.dictionary |> Map.take(@image_fields) |> Map.put("ColorSpace", space),
         {:ok, signature} <- PdfValidator.value_signature(document, attributes) do
      {:ok,
       %{
         key: {samples, signature},
         width: image.width,
         height: image.height,
         membership: source.dictionary["OC"],
         stencil?: signature["ImageMask"] == true,
         encoded?: encoded?
       }}
    else
      false -> invalid(graphics.page, "image dimensions must be positive integers")
      :unresolved -> invalid(graphics.page, "image appearance contains an unresolved reference")
      error -> error
    end
  end

  defp samples(document, source) do
    case PdfValidator.prepare_stream_filters(document, source, []) do
      {:ok, prepared} ->
        with {:ok, bytes} <- Reader.decode_prepared_stream(prepared) do
          {:ok, :crypto.hash(:sha256, bytes), false}
        end

      {:error, {:unsupported_pdf_feature, _}} ->
        # For JPEG, JPX, etc., equality of samples cannot be inferred from
        # different compressed streams. Keep that distinction in the report.
        PdfValidator.charge_reader_budget(:max_work, byte_size(source.stream))
        filters = Map.take(source.dictionary, ["Filter", "DecodeParms"])

        with {:ok, encoding} <- PdfValidator.value_signature(document, filters) do
          {:ok, {encoding, :crypto.hash(:sha256, source.stream)}, true}
        end

      error ->
        error
    end
  end

  defp invalid(page, message) do
    Diagnostics.error(:content, :invalid_pdf_input, message, source: "page #{page}")
  end
end
