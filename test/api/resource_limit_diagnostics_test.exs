defmodule NativeElixirPdfUtilities.ResourceLimitDiagnosticsTest do
  use ExUnit.Case, async: false

  alias NativeElixirPdfUtilities.{Compare, Info, Limits, Render}
  alias NativeElixirPdfUtilities.HtmlToPdf.PdfWriter
  alias NativeElixirPdfUtilities.TestSupport.{Paths, ResourceBudget}

  @page %{size: {20, 20}, boxes: []}

  setup do
    limits = Limits.effective()
    on_exit(fn -> Limits.install(limits) end)
    %{limits: limits}
  end

  @tag :tmp_dir
  test "the two file reads share work and identify the active input", %{
    tmp_dir: dir,
    limits: limits
  } do
    {:ok, pdf} = PdfWriter.render([@page, @page])
    left = Path.join(dir, "left.pdf")
    right = Path.join(dir, "right.pdf")
    File.write!(left, pdf)
    compare = fn -> Compare.compare_files(left, right) end

    assert {:error, {:enoent, %{source: ^right, stage: :file, operation: :compare_files}}} =
             compare.()

    File.write!(right, pdf)
    assert {{:ok, report}, work} = ResourceBudget.measure_operation(:max_work, compare)

    # Identical inputs need two equal reads and no subsequent comparison work.
    for {allowance, path, side} <- [
          {1, left, "original"},
          {div(work, 2), right, "revised"},
          {work - 1, right, "revised"}
        ] do
      Limits.install(%{limits | max_work: allowance})
      error = limit_error(compare.(), Compare, :compare_files)
      assert error.source == path and error.message =~ "max_work"
      if allowance == work - 1, do: assert(error.message =~ "object")
      assert limit_error(Compare.compare(pdf, pdf), Compare, :compare).source == side
    end

    Limits.install(%{limits | max_work: work})
    assert {:ok, ^report} = compare.()
  end

  test "a shared text comparison does not blame the last input", %{limits: limits} do
    pdf = File.read!(Paths.fixture("pdf_reader/object-stream.pdf"))
    revised = :binary.replace(pdf, "Reader", "Second")
    compare = fn -> Compare.compare(pdf, revised) end
    assert {{:ok, %{changed?: true}}, work} = ResourceBudget.measure_operation(:max_work, compare)
    Limits.install(%{limits | max_work: work - 1})
    error = limit_error(compare.(), Compare, :compare)
    assert error.message =~ "max_work"
    refute Map.has_key?(error, :source)
  end

  @tag :tmp_dir
  test "preview work identifies the selected page or the whole sheet", %{
    limits: limits,
    tmp_dir: dir
  } do
    {:ok, pdf} = PdfWriter.render([@page, @page])
    path = Path.join(dir, "pages.pdf")
    File.write!(path, pdf)
    opts = [dpi: 72, format: :rgba]

    for {work, operation, args, source} <- [
          {400, :page, [pdf, 2, opts], "page 2"},
          {400, :page_file, [path, 2, opts], path},
          {400, :thumbnail, [pdf, 2, [width: 20]], "page 2"},
          {800, :pages, [pdf, opts], "page 2"},
          {800, :pages, [pdf, [pages: [2, 1]] ++ opts], "page 1"},
          {960, :contact_sheet, [pdf, [width: 48, columns: 2]], "contact sheet"}
        ] do
      Limits.install(%{limits | max_raster_work: work - 1})
      error = limit_error(apply(Render, operation, args), Render, operation)
      assert error.source == source and error.message =~ "max_raster_work"
      if operation == :page_file, do: assert(error.message =~ "page 2")

      Limits.install(%{limits | max_raster_work: work})
      assert {:ok, _} = apply(Render, operation, args)
    end
  end

  test "a sheet's clipping layer keeps the failing tile's page number", %{limits: limits} do
    box = %{
      type: :rect,
      x: 0,
      y: 0,
      width: 20,
      height: 20,
      fill_color: {1, 0, 0},
      stroke_color: nil,
      stroke_width: 0,
      border_radius: 0
    }

    {:ok, pdf} = PdfWriter.render([@page, %{@page | boxes: [box]}])
    sheet = fn -> Render.contact_sheet(pdf, width: 48, columns: 2, format: :rgba) end

    # The 48x20 sheet, a 20x20 fill and the clipped 22x20 intermediate layer.
    Limits.install(%{limits | max_raster_work: 1799})
    error = limit_error(sheet.(), Render, :contact_sheet)
    assert error.source == "page 2" and error.message =~ "max_raster_work"
    Limits.install(%{limits | max_raster_work: 1800})
    assert {:ok, %{width: 48, height: 20}} = sheet.()
  end

  test "page traversal names the configured page count limit", %{limits: limits} do
    {:ok, pdf} = PdfWriter.render([@page, @page])
    Limits.install(%{limits | max_pages: 1})
    assert limit_error(Info.page_count(pdf), Info, :page_count).message =~ "max_pages"
    Limits.install(%{limits | max_pages: 2})
    assert {:ok, 2} = Info.page_count(pdf)
  end

  test "stream failures identify the binding allowance, including ties and prior charges", %{
    limits: limits
  } do
    pdf = File.read!(Paths.fixture("pdf_reader/object-stream.pdf"))
    assert {:ok, 1} = Info.page_count(pdf)

    # Xref object 7 expands from 41 to 56 bytes, then object 6 needs 289 more.
    for {bytes, ratio, object, byte_limit?, ratio_limit?} <- [
          {1, limits.max_decompression_ratio, 7, true, false},
          {limits.max_decoded_bytes, 1, 7, false, true},
          {41, 1, 7, true, true},
          {42, 1, 7, false, true},
          {56 + 288, 2, 6, true, false}
        ] do
      Limits.install(%{limits | max_decoded_bytes: bytes, max_decompression_ratio: ratio})
      error = limit_error(Info.page_count(pdf), Info, :page_count)
      assert error.message =~ "object #{object} 0"
      assert String.contains?(error.message, "max_decoded_bytes") == byte_limit?
      assert String.contains?(error.message, "max_decompression_ratio") == ratio_limit?
    end

    Limits.install(%{limits | max_decoded_bytes: 56 + 289, max_decompression_ratio: 2})
    assert {:ok, 1} = Info.page_count(pdf)
  end

  defp limit_error(result, module, operation) do
    assert {:error, {:resource_limit_exceeded, diagnostic}} = result

    assert %{
             module: ^module,
             operation: ^operation,
             stage: :limits,
             reason: :resource_limit_exceeded
           } = diagnostic

    diagnostic
  end
end
