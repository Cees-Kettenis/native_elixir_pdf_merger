defmodule NativeElixirPdfUtilities.HtmlToPdf.RenderCollectionTest do
  use ExUnit.Case, async: true

  alias NativeElixirPdfUtilities.HtmlToPdf
  alias HtmlToPdf.{FontFallback, HtmlParser, Layout, PageFurniture, Pagination, Style}
  alias NativeElixirPdfUtilities.Validators.HtmlValidator

  @html "<p>Hi</p>"
  @opts [system_font_discovery: false]

  test "configured and source-context stylesheets must be proper lists" do
    assert {:ok, dom} = HtmlParser.parse_detailed(@html)
    css = "p { color: red }"
    consume = fn _, _, _ -> :ok end

    contexts = fn sources ->
      Style.with_source_style_contexts(
        dom,
        sources,
        HtmlValidator.new_css_budget(),
        consume,
        @opts
      )
    end

    for tail <- [0, nil, :bad] do
      opts = [stylesheets: [{:css, css} | tail]] ++ @opts

      for result <- [
            HtmlToPdf.render(@html, opts),
            Style.compute_detailed(dom, opts),
            contexts.([css | tail])
          ] do
        assert {:error, {:invalid_options, diagnostic}} = result
        assert diagnostic.reason == :invalid_options and diagnostic.stage in [:options, :css]
        assert diagnostic.message =~ "stylesheet"
      end
    end

    assert {:ok, _} = contexts.([])
    assert {:ok, _} = contexts.([css])
    assert {:ok, _} = Style.compute_detailed(dom, stylesheets: [])

    assert {:ok, styled} =
             Style.compute_detailed(dom, stylesheets: [{:css, "p { color: blue }"}, {:css, css}])

    assert hd(styled.children).style.color == {1, 0, 0}
    assert {:ok, _} = HtmlToPdf.render(@html, stylesheets: [{:css, css}])
  end

  test "style, fallback and layout reject improper children at the root or inside elements" do
    assert {:ok, dom} = HtmlParser.parse_detailed(@html)
    assert {:ok, styled} = Style.compute_detailed(dom, @opts)
    assert {:ok, resolved} = FontFallback.resolve(styled)
    assert {:ok, _} = Layout.layout(resolved)

    for invalid <- improper_trees(dom) do
      assert {:error, {:invalid_document, %{stage: :style, source: "children", message: message}}} =
               Style.compute_detailed(invalid, @opts)

      assert message =~ "proper list"
    end

    for invalid <- improper_trees(styled) do
      assert {:error,
              {:invalid_document,
               %{stage: :font, operation: :resolve_fonts, module: FontFallback}}} =
               FontFallback.resolve(invalid)

      assert {:error,
              {:invalid_layout, %{stage: :layout, operation: :layout, source: "children"}}} =
               Layout.layout(invalid)
    end

    [p] = styled.children
    marker = hd(p.children)

    invalid = %{
      styled
      | children: [%{p | style: Map.put(p.style, :_list_marker, [marker | nil])}]
    }

    assert {:error, {:invalid_document, %{stage: :font}}} = FontFallback.resolve(invalid)
    assert {:error, :invalid_layout} = Layout.layout(invalid)
  end

  defp improper_trees(%{children: [p]} = tree) do
    [%{tree | children: [p | 0]}, %{tree | children: [%{p | children: p.children ++ :bad}]}]
  end

  test "layout rejects invalid text decorations and improper line lists" do
    assert {:ok, dom} = HtmlParser.parse_detailed("<p style='text-decoration: underline'>Hi</p>")
    assert {:ok, styled} = Style.compute_detailed(dom, @opts)
    assert {:ok, _} = Layout.layout(styled)
    [paragraph] = styled.children
    [decoration] = paragraph.style._text_decorations

    for invalid <- [
          [decoration | :bad],
          [%{decoration | lines: [:underline | 0]}],
          [%{decoration | style: :unknown}]
        ] do
      style = %{paragraph.style | _text_decorations: invalid}

      assert {:error, :invalid_layout} =
               Layout.layout(%{styled | children: [%{paragraph | style: style}]})
    end
  end

  test "pagination and page furniture reject improper page, box and target lists" do
    assert {:ok, dom} = HtmlParser.parse_detailed(@html)
    assert {:ok, styled} = Style.compute_detailed(dom, @opts)
    assert {:ok, layout} = Layout.layout(styled, margin: 72)
    assert {:ok, [page]} = Pagination.paginate(layout)
    box = hd(layout.boxes)
    {document, tree} = scope = {make_ref(), make_ref()}
    target = %{identity: {document, tree, make_ref()}, source: "anchor"}

    for invalid <- [
          %{layout | boxes: [box | 0]},
          %{layout | boxes: [%{type: :glyph_group, actual_text: "Hi", boxes: [box | :bad]}]},
          %{layout | boxes: [Map.put(box, :fieldset_ancestors, [make_ref() | nil])]},
          Map.merge(layout, %{link_scope: scope, link_expected_targets: [target | nil]})
        ] do
      assert {:error,
              {:invalid_layout, %{stage: :pagination, operation: :paginate, message: message}}} =
               Pagination.paginate(invalid)

      assert message != ""
    end

    opts = [page_furniture: [header: "Header"]]
    assert {:ok, [decorated]} = PageFurniture.decorate([page], layout, opts)
    assert length(decorated.boxes) > length(page.boxes)

    for pages <- [
          [page | 0],
          [Map.delete(%{page | boxes: page.boxes ++ :bad}, :margins)],
          [Map.put(%{page | boxes: page.boxes ++ :bad}, :margins, layout.margins)]
        ] do
      assert {:error, {:invalid_layout, diagnostic}} = PageFurniture.decorate(pages, layout, opts)
      assert %{stage: :layout, operation: :decorate_pages, module: PageFurniture} = diagnostic
      assert diagnostic.message =~ "proper"
    end
  end
end
