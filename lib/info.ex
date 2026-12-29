defmodule NativeElixirPdfUtilities.Info do
  @moduledoc """
  Reads PDF document information and page geometry and updates common metadata.

  Information updates append an incremental revision. The existing PDF bytes
  and unspecified metadata remain available. Metadata reads select the preferred store for each
  field using the effective PDF version.
  """

  alias NativeElixirPdfUtilities.{Diagnostics, Operation}
  alias NativeElixirPdfUtilities.Pdf.InfoWriter
  alias NativeElixirPdfUtilities.Pdf.IncrementalWriter
  alias NativeElixirPdfUtilities.Pdf.Reader
  alias NativeElixirPdfUtilities.Validators.InfoValidator
  alias NativeElixirPdfUtilities.Validators.IncrementalValidator
  alias NativeElixirPdfUtilities.Validators.{PdfVersionValidator, ProtectionValidator}

  @typedoc "Common document metadata fields."
  @type info :: InfoValidator.info()

  @typedoc """
  One effective page size.

  Width and height are PDF points. MediaBox coordinates remain in the page's
  default user-space units before applying its UserUnit scale.
  """
  @type page_size :: InfoValidator.page_size()

  @type error_reason ::
          :operation_worker_failed
          | :invalid_options
          | :unsupported_form
          | Reader.error_reason()

  @doc """
  Returns common metadata fields. PDF 1.x prefers the active Info dictionary
  and PDF 2.0 prefers document-level XMP. Each uses the other store for missing
  fields. Pass `source: :info` to read only the dictionary, or
  `source: :prefer_xmp` to prefer XMP for any version.

  Missing fields are returned as `nil`. PDF dates are validated and converted
  to `NaiveDateTime`; timezone suffixes are validated while the written
  wall-clock value is retained.
  """
  @spec get(binary()) ::
          {:ok, info()} | {:error, {error_reason(), Diagnostics.diagnostic()}}
  @spec get(binary(), keyword()) ::
          {:ok, info()} | {:error, {error_reason(), Diagnostics.diagnostic()}}
  def get(pdf, opts \\ []) do
    Operation.run_with_context(__MODULE__, :get_info, fn ->
      with {:ok, opts} <- InfoValidator.read_options(opts),
           {:ok, context} <- Reader.read_context(pdf, opts[:password]) do
        InfoValidator.prepare_info(context, Keyword.get(opts, :source, :auto))
      end
    end)
  end

  @doc "Returns the effective version declared by the PDF header and active catalog."
  @spec version(binary(), keyword()) ::
          {:ok, String.t()} | {:error, {error_reason(), Diagnostics.diagnostic()}}
  def version(pdf, opts \\ []) do
    Operation.run_with_context(__MODULE__, :version, fn ->
      with {:ok, opts} <- ProtectionValidator.input_options(opts),
           {:ok, context} <- Reader.read_context(pdf, opts[:password]) do
        {:ok, PdfVersionValidator.format(context.declaration.version)}
      end
    end)
  end

  @doc """
  Applies a patch to common PDF information fields and returns an updated PDF.

  Omitted fields remain unchanged and `nil` removes a field. Text values must
  be valid UTF-8. Dates accept `Date`, `NaiveDateTime`, `DateTime`, ISO 8601
  strings, and valid PDF date strings. Dates must be representable with a
  four-digit year from 0000 to 9999; negative years return a diagnostic.

  PDF 1.7 updates the existing metadata stores. PDF 2.0 writes common
  fields to XMP, removes patched descriptive fields from the Info dictionary,
  and synchronizes dates in the legacy dictionary when applicable.

  Edits keep PDF 2.0 inputs at 2.0 and otherwise default to 1.7. Pass
  `pdf_version: 2` to upgrade a 1.x document. An empty patch with an explicit
  target can update the version or supply missing PDF 2.0 file identifiers.
  """
  @spec put(binary(), map() | keyword()) ::
          {:ok, binary()} | {:error, {error_reason(), Diagnostics.diagnostic()}}
  @spec put(binary(), map() | keyword(), keyword()) ::
          {:ok, binary()} | {:error, {error_reason(), Diagnostics.diagnostic()}}
  def put(pdf, fields, opts \\ []) do
    Operation.run_with_context(__MODULE__, :put_info, fn ->
      with {:ok, target} <- IncrementalValidator.target(opts),
           {:ok, patch} <- InfoValidator.prepare_patch(fields),
           {:ok, context} <- Reader.read_context(pdf, opts[:password]) do
        write_metadata(Map.put(context, :approval_edit, :metadata), patch, target)
      end
    end)
  end

  defp write_metadata(context, patch, target) do
    if map_size(patch) == 0 do
      with {:ok, _prepared} <- InfoValidator.prepare_write(context, patch),
           do: IncrementalWriter.write(context, [], target)
    else
      target = IncrementalValidator.effective_target(context, target)

      with {:ok, prepared} <- InfoValidator.prepare_metadata_revision(context, patch, target),
           do: InfoWriter.write_metadata(context, prepared, target)
    end
  end

  @doc """
  Returns the validated number of pages in a PDF.
  """
  @spec page_count(binary()) ::
          {:ok, non_neg_integer()} | {:error, {error_reason(), Diagnostics.diagnostic()}}
  @spec page_count(binary(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, {error_reason(), Diagnostics.diagnostic()}}
  def page_count(pdf, opts \\ []) do
    Operation.run_with_context(__MODULE__, :page_count, fn ->
      with {:ok, opts} <- ProtectionValidator.input_options(opts),
           {:ok, context} <- Reader.read_context(pdf, opts[:password]) do
        {:ok, length(context.pages)}
      end
    end)
  end

  @doc """
  Returns each page's effective MediaBox size and normalized rotation.

  Width and height use PDF points, including the page's UserUnit scale, and
  reflect page rotation. MediaBox coordinates remain in default user-space
  units. Page numbers begin at one.
  """
  @spec page_sizes(binary()) ::
          {:ok, [page_size()]} | {:error, {error_reason(), Diagnostics.diagnostic()}}
  @spec page_sizes(binary(), keyword()) ::
          {:ok, [page_size()]} | {:error, {error_reason(), Diagnostics.diagnostic()}}
  def page_sizes(pdf, opts \\ []) do
    Operation.run_with_context(__MODULE__, :page_sizes, fn ->
      with {:ok, opts} <- ProtectionValidator.input_options(opts),
           {:ok, context} <- Reader.read_context(pdf, opts[:password]) do
        InfoValidator.prepare_page_sizes(context)
      end
    end)
  end

  @doc """
  Returns whether the active PDF trailer declares encryption.

  This validates the header, cross-reference chain, and trailer without trying
  to decrypt or interpret encrypted document objects.
  """
  @spec encrypted?(binary()) ::
          {:ok, boolean()} | {:error, {error_reason(), Diagnostics.diagnostic()}}
  def encrypted?(pdf) do
    Operation.run_with_context(__MODULE__, :encryption_status, fn ->
      case Reader.probe(pdf) do
        {:ok, probe} -> {:ok, probe.encrypted?}
        {:error, _} = probe_error -> probe_error
      end
    end)
  end
end
