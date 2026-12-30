alias NativeElixirPdfUtilities.TestSupport.Paths

defmodule NativeElixirPdfUtilities.HtmlToPdf.RootContainingBoxTest do
  use ExUnit.Case, async: true
  alias NativeElixirPdfUtilities.{HtmlToPdf, Outlines, Text}
  alias NativeElixirPdfUtilities.HtmlToPdf.{HtmlParser, Layout, Pagination, PdfWriter, Style}

  @image "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAABAAAAAICAIAAAB/FOjAAAAAGElEQVR4nGM4oSGHFYkELMCKGEY10EIDAJ7zhIFJAvtOAAAAAElFTkSuQmCC"

  test "boxless roots keep adjacent inline content together and preserve intervening blocks" do
    html =
      "<div style='display:contents;padding:30pt'>A<span>B</span></div>C" <>
        "<p style='margin:0'>D</p><span>E</span><br>F"

    assert {:ok, dom} = HtmlParser.parse_detailed(html)
    assert {:ok, styled} = Style.compute_detailed(dom)
    assert {:ok, layout} = Layout.layout(styled, page_size: {180, 150}, margin: 9)

    text = Enum.filter(layout.boxes, &(&1.type == :text))
    assert Enum.map_join(text, & &1.text) == "ABCDEF"
    assert [first, middle, last, final] = Enum.chunk_by(text, & &1.y)
    assert Enum.map_join(first, & &1.text) == "ABC"
    assert Enum.all?([first, middle, last, final], &(hd(&1).x == 9))

    assert {:ok, pages} = Pagination.paginate(layout)
    assert {:ok, pdf} = PdfWriter.render(pages)
    assert {:ok, "ABC\nD\nE\nF"} = Text.extract(pdf)
  end

  test "a boxless body preserves the heading outline and generated text without body edges" do
    html = """
    <style>body, h1 {display:contents; padding:12pt; border:4pt solid red}
    body::before {content:'Start '} body::after {content:' End'}</style>
    <body><h1>Chapter</h1></body>
    """

    assert {:ok, pdf} = HtmlToPdf.render(html, outlines: :headings, margin: 0)
    assert {:ok, "Start Chapter End"} = Text.extract(pdf)
    assert {:ok, [%{page: 1, title: "Chapter"}]} = Outlines.get(pdf)
  end

  test "root inline formatting uses the html alignment and groups adjacent atomic boxes" do
    html =
      "<html style='text-align:right'><body style='display:contents'>" <>
        "<span style='display:inline-flex'>A</span><span style='display:inline-flex'>B</span>" <>
        "</body></html>"

    assert {:ok, dom} = HtmlParser.parse_detailed(html)
    assert {:ok, styled} = Style.compute_detailed(dom)
    assert {:ok, layout} = Layout.layout(styled, page_size: {180, 150}, margin: 0)
    assert [a, b] = Enum.filter(layout.boxes, &(&1.type == :text))
    assert a.y == b.y and a.x < b.x
    assert_in_delta b.x + b.width, 180, 0.01
  end

  test "a root image joins adjacent text but keeps its original box when alone" do
    image = "<img src='#{@image}'>"
    assert {:ok, dom} = HtmlParser.parse_detailed(image)
    assert {:ok, tree} = Style.compute_detailed(dom)
    assert {:ok, %{boxes: [%{type: :image} = single]}} = Layout.layout(tree)

    assert {:ok, dom} = HtmlParser.parse_detailed("<div style='display:contents'>#{image}A</div>")
    assert {:ok, tree} = Style.compute_detailed(dom)
    assert {:ok, layout} = Layout.layout(tree)
    assert [picture, text] = Enum.filter(layout.boxes, &(&1.type in [:image, :text]))
    assert picture.width == single.width and picture.height == single.height
    assert text.text == "A" and text.x == picture.x + picture.width
  end

  test "root authored and constrained widths define body percentage references" do
    for {root, expected} <- [
          {"width:200pt", 50.0},
          {"width:50%;max-width:120pt", 30.0},
          {"width:20pt;min-width:100pt", 25.0}
        ] do
      html =
        "<html style='#{root}'><body style='margin:0;width:50%'><img src='#{@image}' style='display:block;width:50%'></body></html>"

      assert {:ok, dom} = HtmlParser.parse_detailed(html)
      assert {:ok, styled} = Style.compute_detailed(dom)
      assert {:ok, layout} = Layout.layout(styled, page_size: {300, 200}, margin: 0)
      [image] = Enum.filter(layout.boxes, &(&1.type == :image))
      assert image.width == expected
    end
  end

  test "root edges, automatic margins and border-box sizing allocate and paint one border box" do
    html =
      "<html style='width:75%;max-width:180pt;min-width:100pt;height:120pt;box-sizing:border-box;padding:10pt;border:2pt solid #345;margin:10pt auto'><body style='margin:0;width:50%;height:50%'><img src='#{@image}' style='display:block;width:100%;height:50%'></body></html>"

    assert {:ok, dom} = HtmlParser.parse_detailed(html)
    assert {:ok, styled} = Style.compute_detailed(dom)
    assert {:ok, layout} = Layout.layout(styled, page_size: {300, 200}, margin: 0)
    [image] = Enum.filter(layout.boxes, &(&1.type == :image))
    assert {image.x, image.y, image.width, image.height} == {71.5, 154.25, 78.5, 24.25}

    [border] =
      Enum.filter(
        layout.boxes,
        &(Map.get(&1, :border_widths) == %{top: 1.5, right: 1.5, bottom: 1.5, left: 1.5})
      )

    assert {border.x, border.y, border.width, border.height} == {60.0, 70.0, 180.0, 120.0}
  end

  test "auto root width deducts its fixed outer and inner edges once" do
    html =
      "<html style='padding:10pt;border:2pt solid #345;margin:10pt 15pt'><body style='margin:0;height:80pt'><img src='#{@image}' style='display:block;width:100%;height:50%'></body></html>"

    assert {:ok, dom} = HtmlParser.parse_detailed(html)
    assert {:ok, styled} = Style.compute_detailed(dom)
    assert {:ok, layout} = Layout.layout(styled, page_size: {300, 200}, margin: 0)
    [image] = Enum.filter(layout.boxes, &(&1.type == :image))
    assert {image.x, image.y, image.width, image.height} == {26.5, 138.5, 247.0, 40.0}
  end

  test "root forged horizontal geometry is rejected before paint with shared diagnostics" do
    for root <- [
          %{width: -1},
          %{margin: %{top: 0, left: 0}},
          %{margin_inline_auto: %{left: true}},
          %{border_styles: :solid},
          %{border_styles: nil},
          %{
            border_styles: %{
              top: :solid,
              left: :solid,
              bottom: :solid,
              right: :solid,
              extra: :none
            }
          },
          %{border_colors: %{top: :invalid}},
          %{border_radius: -1}
        ] do
      assert {:error, {:invalid_layout, diagnostic}} =
               Layout.layout(%{type: :document, children: [], document_root_sizing: root})

      assert diagnostic.stage == :layout and diagnostic.source == "document_root_sizing"
    end
  end

  test "a root fragment target retains the root border origin" do
    html =
      "<html id='root' style='width:100pt;margin:10pt auto'><body style='margin:0'><a href='#root'>Jump</a></body></html>"

    assert {:ok, pdf} =
             NativeElixirPdfUtilities.HtmlToPdf.render(html,
               page_size: {300, 200},
               margin: 0,
               system_font_discovery: false
             )

    assert pdf =~ "/XYZ 100 190 null]"
  end

  @tag :browser_parity
  @tag :root_containing_box_original
  test "root box dimensions, padding, borders and margins match original Chromium" do
    for name <- [
          "html_root_containing_box.html",
          "html_root_auto_box.html",
          "html_root_child_box.html"
        ] do
      fixture = Paths.fixture("html_to_pdf/browser_parity/#{name}")

      stats =
        NativeElixirPdfUtilities.TestSupport.PdfVisualCompare.assert_browser_match!(fixture,
          artifact_dir: "tmp/browser_parity/#{name}",
          render_opts: [base_url: Paths.project(".")],
          max_changed_ratio: 0.01,
          max_average_delta: 0.01
        )

      assert stats.page_count == 1
    end
  end
end
