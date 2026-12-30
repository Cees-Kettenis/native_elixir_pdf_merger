defmodule NativeElixirPdfUtilities.OptionValidationTest do
  use ExUnit.Case, async: true

  alias NativeElixirPdfUtilities.{HtmlToPdf, Stamp, Text}
  alias HtmlToPdf.{HtmlParser, Layout, Pagination, PdfWriter, Style}
  alias NativeElixirPdfUtilities.Pdf.Reader

  @tag :tmp_dir
  test "text and stamp operations reject repeated keys before consuming a password", %{
    tmp_dir: dir
  } do
    assert {:ok, pdf} = HtmlToPdf.render("<p>Sample</p>", system_font_discovery: false)
    path = Path.join(dir, "source.pdf")
    File.write!(path, pdf)
    assert {:ok, "Sample"} = Text.extract_file(path, layout: false, password: "")

    assert {:ok, %{pages: [_]}} =
             Text.extract_spans(pdf, order: :source, actual_text: true, password: "")

    repeated = [password: "", password: "private"]

    for {operation, result} <- [
          extract: Text.extract(pdf, repeated),
          extract_spans: Text.extract_spans(pdf, repeated),
          extract_file: Text.extract_file(path, repeated),
          extract_file_spans: Text.extract_file_spans(path, repeated),
          extract: Text.extract(pdf, layout: true, layout: false),
          extract_spans: Text.extract_spans(pdf, order: :source, order: :visual),
          extract_spans: Text.extract_spans(pdf, actual_text: false, actual_text: false),
          stamp_text: Stamp.text(pdf, "Note", repeated),
          watermark: Stamp.watermark(pdf, "Note", repeated),
          page_numbers: Stamp.page_numbers(pdf, repeated),
          overlay_pdf: Stamp.overlay(pdf, pdf, overlay_password: "", overlay_password: "private")
        ] do
      assert_invalid_options(result, operation)
    end
  end

  @tag :tmp_dir
  test "HTML rendering and the page writer reject ambiguous options without replacing files", %{
    tmp_dir: dir
  } do
    html = "<input name=x>"
    source = Path.join(dir, "source.html")
    destination = Path.join(dir, "output.pdf")
    File.write!(source, html)
    File.write!(destination, "original")
    pages = [%{size: {100, 100}, boxes: []}]

    for opts <- [
          [forms: :interactive, forms: :static],
          [page_furniture: false, page_furniture: [header: "Second"]],
          [pdf_version: 2, pdf_version: 1],
          [tagged: false, tagged: true],
          [page_size: :a4, page_size: :letter],
          [encryption: [owner_password: "private"], encryption: []],
          [fonts: [], fonts: :invalid],
          List.duplicate({:margin, 0}, 100)
        ] do
      assert_invalid_options(HtmlToPdf.render(html, opts), :render)
      assert_invalid_options(HtmlToPdf.render_file(source, destination, opts), :render_file)
      assert_invalid_options(PdfWriter.render(pages, opts), :write_pdf)
    end

    assert_invalid_options(PdfWriter.render(pages, pdf_verison: 2), :write_pdf)
    assert File.read!(destination) == "original"
  end

  test "style, writer and renderer reject invalid tagging and language options consistently" do
    html = "<h1 style='display:contents'>Title</h1>"
    assert {:ok, dom} = HtmlParser.parse_detailed(html)
    assert {:ok, tree} = Style.compute_detailed(dom, tagged: false)
    assert {:ok, layout} = Layout.layout(tree)
    assert {:ok, pages} = Pagination.paginate(layout)

    for {option, opts} <- [
          tagged: [tagged: "false", lang: "en"],
          tagged: [tagged: nil],
          lang: [tagged: true, lang: <<255>>],
          lang: [tagged: true, lang: "??"],
          lang: [tagged: true, lang: ""],
          lang: [tagged: false, lang: nil]
        ] do
      assert {:error,
              {:invalid_options, %{stage: :options, reason: :invalid_options, message: message}}} =
               Style.compute_detailed(dom, opts)

      assert message =~ Atom.to_string(option)
      assert_invalid_options(HtmlToPdf.render(html, opts), :render)
      assert_invalid_options(PdfWriter.render(pages, opts), :write_pdf)
    end

    assert {:ok, plain} = PdfWriter.render(pages, tagged: false)
    assert {:ok, context} = Reader.read_validated(plain)
    refute Map.has_key?(context.catalog, "StructTreeRoot")

    assert {:ok, tagged} = PdfWriter.render(pages, tagged: true, lang: "en-GB")
    assert {:ok, %{pages: [page]} = context} = Reader.read_validated(tagged)
    assert context.catalog["Lang"] == {:string, "en-GB"}
    assert Map.has_key?(context.catalog, "StructTreeRoot")
    assert {:ok, stream} = Reader.decoded_stream(context.document, page.dictionary["Contents"])
    assert stream =~ "/Artifact BMC"
  end

  test "nested page furniture definitions retain the last template for each position and variant" do
    furniture = [header: "First", header: [default: "Old", default: "Last"]]
    assert {:ok, pdf} = HtmlToPdf.render("<p>Body</p>", margin: 48, page_furniture: furniture)
    assert {:ok, text} = Text.extract(pdf, layout: false)
    assert text =~ "Body"
    assert text =~ "Last"
    refute text =~ "Old"
    refute text =~ "First"
  end

  defp assert_invalid_options(result, operation) do
    assert {:error,
            {:invalid_options,
             %{reason: :invalid_options, stage: :options, operation: ^operation} = diagnostic}} =
             result

    assert is_binary(diagnostic.message)
    refute inspect(diagnostic) =~ "private"
  end
end
