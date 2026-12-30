defmodule NativeElixirPdfUtilities.RenderTest do
  use ExUnit.Case, async: true

  alias NativeElixirPdfUtilities.{Compare, HtmlToPdf, Render}
  alias NativeElixirPdfUtilities.Pdf.IncrementalWriter
  alias NativeElixirPdfUtilities.TestSupport.{Paths, PdfVisualCompare, ResourceBudget}
  alias NativeElixirPdfUtilities.Validators.ResourceBudgetValidator

  @red <<255, 0, 0, 255>>
  @blue <<0, 0, 255, 255>>
  @white <<255, 255, 255, 255>>

  @tag :tmp_dir
  test "page, thumbnail and bounded file reads use the same page geometry", %{tmp_dir: dir} do
    pdf = document()
    path = Path.join(dir, "input.pdf")

    assert {:error, {:enoent, %{stage: :file, source: ^path, operation: :page_file}}} =
             Render.page_file(path, 1)

    File.write!(path, pdf)

    assert {:ok, <<137, "PNG", _::binary-size(12), 8::32, 4::32, _::binary>> = png} =
             Render.page(pdf, 1)

    assert {:ok, ^png} = Render.page_file(path, 1)
    assert {:ok, ^png} = Render.thumbnail(pdf, 1, width: 8)
    assert {:ok, <<_::binary-size(16), 200::32, 100::32, _::binary>>} = Render.thumbnail(pdf, 1)

    assert {:error, {:invalid_options, %{operation: :page}}} =
             Render.page(pdf, 1, dpi: 1, height: 2)

    assert {:error, {:page_out_of_bounds, %{operation: :thumbnail}}} = Render.thumbnail(pdf, 3)
  end

  test "pages returns one PNG binary per page in document order by default" do
    pdf = document()

    assert {:ok, [<<137, "PNG", _::binary>> = first, <<137, "PNG", _::binary>> = second]} =
             Render.pages(pdf)

    assert {:ok, ^first} = Render.page(pdf, 1)
    assert {:ok, ^second} = Render.page(pdf, 2)
  end

  test "a fractional square has no extra row or column in previews, batches and sheets" do
    square = %{width: 120, height: 120, data: :binary.copy(@red, 120 * 120)}

    for side <- [100, 100.11] do
      assert {:ok, pdf} =
               HtmlToPdf.render("<style>html{background:red}</style>",
                 page_size: {side, side},
                 margin: 0
               )

      for sizing <- [[width: 120], [height: 120]] do
        assert {:ok, <<137, "PNG", _::binary-size(12), 120::32, 120::32, _::binary>> = png} =
                 Render.page(pdf, 1, sizing)

        assert {:ok, ^png} = Render.thumbnail(pdf, 1, sizing)
        assert {:ok, ^square} = Render.page(pdf, 1, [format: :rgba] ++ sizing)
        assert {:ok, [^square]} = Render.pages(pdf, [format: :rgba] ++ sizing)
      end

      assert {:ok, ^square} = Render.contact_sheet(pdf, width: 120, format: :rgba)
    end
  end

  test "scaled regions round real fractions up on either side of an exact aspect ratio" do
    pdf =
      document("1 0 0 rg 0 0 201 401 re f", %{
        "MediaBox" => [0, 0, 200.22, 400.44],
        "Rotate" => 90
      })

    red = %{width: 120, height: 60, data: :binary.copy(@red, 120 * 60)}
    blue = %{red | data: :binary.copy(@blue, 120 * 60)}
    assert {:ok, [^red, ^blue]} = Render.pages(pdf, width: 120, format: :rgba)
    row = :binary.copy(@red, 120) <> :binary.copy(@white, 8) <> :binary.copy(@blue, 120)

    assert {:ok, %{width: 248, height: 60, data: data}} =
             Render.contact_sheet(pdf, width: 248, format: :rgba)

    assert data == :binary.copy(row, 60)

    for {side, pixels} <- [{100.1099, 120}, {100.11, 120}, {100.1101, 121}] do
      assert {:ok, %{width: 120, height: ^pixels}} =
               Render.page(pdf, 1, width: 120, region: [0, 0, 100.11, side], format: :rgba)

      assert {:ok, %{height: 120, width: ^pixels}} =
               Render.page(pdf, 1, height: 120, region: [0, 0, side, 100.11], format: :rgba)
    end

    assert {:ok, %{width: 27, height: 54}} =
             Render.page(pdf, 1, dpi: 75, region: [0, 0, 25.92, 51.84], format: :rgba)
  end

  @tag :browser_parity
  @tag :tmp_dir
  test "a scaled square crop matches the solid Chromium and Poppler background", %{tmp_dir: dir} do
    fixture = Paths.fixture("html_to_pdf/browser_parity/body_padding_background.html")
    PdfVisualCompare.assert_browser_match!(fixture, artifact_dir: dir, max_average_delta: 0.01)
    pdf = File.read!(Path.join(dir, "native.pdf"))

    # Below the text the background is uniform, so scaling a 100.11 pt square
    # must reproduce the solid 120 px reference crop without any border.
    assert {:ok, png} = Render.page(pdf, 1, width: 120, region: [0, 60, 100.11, 160.11])

    for engine <- ["chromium", "native"] do
      page = PdfVisualCompare.read_ppm!(Path.join(dir, "#{engine}-1.ppm"))

      pixels =
        for y <- 60..179, into: <<>>, do: binary_part(page.pixels, y * page.width * 3, 120 * 3)

      assert pixels == :binary.copy(<<221, 255, 221>>, 120 * 120)

      assert %{data: ^pixels} =
               PdfVisualCompare.assert_preview!(png, %{width: 120, height: 120, pixels: pixels})
    end
  end

  test "an asset resolver reads each PDF's own fields even with identical object numbers" do
    old = File.read!(Paths.fixture("pdf_page_content/rotated-form-fields.pdf"))
    new = :binary.replace(old, "(OLD)", "(NEW)")
    assert {:ok, first} = Render.page(old, 1)
    assert {:ok, second} = Render.page(new, 1)
    refute first == second

    for {a, b} <- [{old, new}, {new, old}] do
      assert_resolved_previews(fn
        "a.png" -> Render.page(a, 1, dpi: 72)
        "b.png" -> Render.page(b, 1)
      end)
    end
  end

  test "a failed nested preview leaves the next RGBA selection independent" do
    old = File.read!(Paths.fixture("pdf_page_content/rotated-form-fields.pdf"))
    new = :binary.replace(old, "(OLD)", "(NEW)")
    opts = [pages: [2, 1], format: :rgba]
    assert {:ok, expected} = Render.pages(new, opts)
    invalid = document("Q")
    owner = self()

    resolver = fn _ ->
      with {:ok, png} <- Render.page(old, 1, dpi: 72) do
        send(owner, Render.page(invalid, 1))
        send(owner, Render.pages(new, opts))
        {:ok, png}
      end
    end

    assert {:ok, _} =
             HtmlToPdf.render("<img src='preview.png'>",
               asset_resolver: resolver,
               system_font_discovery: false
             )

    assert_received {:error, {:invalid_pdf_input, %{operation: :page}}}
    assert_received {:ok, ^expected}
  end

  test "nested previews use their own embedded fonts and emit glyphs on each sheet" do
    [hello, world] =
      for text <- ["HELLO", "WORLD"] do
        assert {:ok, pdf} =
                 HtmlToPdf.render("<p>#{text}</p>",
                   page_size: {120, 64},
                   margin: 0,
                   system_font_discovery: false
                 )

        pdf
      end

    for {a, b} <- [{hello, world}, {world, hello}, {hello, hello}] do
      assert_resolved_previews(fn
        "a.png" -> Render.contact_sheet(a, width: 120)
        "b.png" -> Render.contact_sheet(b, width: 120)
      end)
    end
  end

  defp assert_resolved_previews(preview) do
    owner = self()
    assert {:ok, a} = preview.("a.png")
    assert {:ok, b} = preview.("b.png")

    resolver = fn %{reference: name} ->
      result = preview.(name)
      send(owner, {name, result})
      result
    end

    assert {:ok, _} =
             HtmlToPdf.render("<img src='a.png'><img src='b.png'>",
               asset_resolver: resolver,
               system_font_discovery: false
             )

    assert_received {"a.png", {:ok, ^a}}
    assert_received {"b.png", {:ok, ^b}}
  end

  test "ordered selections share a document, and a sheet leaves a transparent gutter" do
    pdf = document()
    assert {:ok, [blue, red]} = Render.pages(pdf, pages: [2, 1], dpi: 72, format: :rgba)
    assert red == %{width: 4, height: 2, data: :binary.copy(@red, 8)}
    assert blue == %{width: 4, height: 2, data: :binary.copy(@blue, 8)}

    assert {:ok, %{width: 16, height: 2, data: pixels}} =
             Render.contact_sheet(pdf,
               columns: 2,
               width: 16,
               background: :transparent,
               format: :rgba
             )

    row = :binary.copy(@red, 4) <> :binary.copy(<<0>>, 32) <> :binary.copy(@blue, 4)
    assert pixels == row <> row

    assert {:ok, %{width: 2, height: 1, data: <<10, 11, 12, 255, 255, 0, 0, 255>>}} =
             Render.page(document("1 0 0 rg 1 1 1 1 re f"), 1,
               dpi: 72,
               region: [0, 0, 2, 1],
               background: "#0a0b0c",
               format: :rgba
             )
  end

  test "region coordinates follow rotation, crop offset and UserUnit" do
    opts = %{"Rotate" => 90, "CropBox" => [1, 0, 4, 2], "UserUnit" => 2}
    pdf = document("1 0 0 rg 1 0 1 1 re f", opts)
    assert {:ok, %{width: 4, height: 6, data: data}} = Render.page(pdf, 1, dpi: 72, format: :rgba)
    assert data == :binary.copy(@red <> @red <> @white <> @white, 2) <> :binary.copy(@white, 16)

    assert {:ok, %{data: @red}} =
             Render.page(pdf, 1, region: [0, 0, 2, 2], height: 1, format: :rgba)
  end

  @tag :tmp_dir
  test "comparison detects narrower digits even when spacing preserves the advance", %{
    tmp_dir: dir
  } do
    original = digits("(100000) Tj")
    narrow = digits("50 Tz 18 Tc (100000) Tj")

    [before, after_scaling] =
      for pdf <- [original, narrow] do
        [reference | _] = PdfVisualCompare.rasterize_pdf!(pdf, artifact_dir: dir)
        assert {:ok, %{data: pixels}} = Render.page(pdf, 1, dpi: 72, format: :rgba)
        [reference.pixels, for(<<rgb::24, 255 <- pixels>>, into: <<>>, do: <<rgb::24>>)]
      end

    for {a, b} <- Enum.zip(before, after_scaling) do
      assert PdfVisualCompare.diff_stats(a, b).changed_pixels > 1_000
    end

    for mode <- [:strict, :visual] do
      assert {:ok, %{complete?: true, changed?: true, changes: [change]}} =
               Compare.compare(original, narrow, mode: mode, position_tolerance: 0)

      assert %{type: :layout, action: :resized, original: a, revised: b} = change
      assert a.text == b.text and a.text == "100000"
      assert a.rect == b.rect and a.rect == [10, 46, 118, 76]
      assert a.style.horizontal_size == 30 and b.style.horizontal_size == 15
    end

    assert {:ok, %{changed?: false}} = Compare.compare(original, narrow, mode: :content)
    assert {:ok, %{changed?: false}} = Compare.compare(original, narrow, compare_layout: false)
  end

  test "equivalent glyph transforms and split runs preserve layout while digit edits remain text changes" do
    original = digits("(100000) Tj")
    narrow = digits("50 Tz 18 Tc (100000) Tj")

    for equivalent <- [
          "0.5 0 0 1 10 30 Tm 18 Tc [(10) (0000)] TJ",
          "2 0 0 1 10 30 Tm 25 Tz 18 Tc (100) Tj (000) Tj"
        ] do
      assert {:ok, %{changed?: false, complete?: true}} =
               Compare.compare(narrow, digits(equivalent), position_tolerance: 0)
    end

    mixed = digits("(100) Tj 50 Tz 18 Tc (000) Tj")

    assert {:ok, %{changes: [%{type: :layout, revised: %{style: %{runs: runs}}}]}} =
             Compare.compare(original, mixed)

    assert [%{offset: 0, horizontal_size: 30.0}, %{offset: 3, horizontal_size: 15.0}] = runs

    assert {:ok, %{changes: [%{type: :text, action: :modified}]}} =
             Compare.compare(original, digits("(100001) Tj"))

    balanced = digits("[(1) -145 (0) -145 (0) -145 (0) 145 (0) 145 (0) 145] TJ")

    assert {:ok, %{changes: [%{type: :layout, action: :resized}]}} =
             Compare.compare(original, balanced)

    moved = digits("1 0 0 1 10.5 30 Tm (100000) Tj")
    assert {:ok, %{changed?: false}} = Compare.compare(original, moved)

    assert {:ok, %{changes: [%{action: :moved}]}} =
             Compare.compare(original, moved, position_tolerance: 0)
  end

  test "long columns of scaled digits share the comparison work allowance" do
    rows = String.duplicate("(100000) Tj 0 35 Td ", 256)
    original = digits(rows, 9000)
    narrow = digits("50 Tz 18 Tc " <> rows, 9000)
    compare = fn -> Compare.compare(original, narrow) end

    assert {{:ok, %{changes: [%{action: :resized, original: before}]} = report}, work} =
             ResourceBudget.measure_operation(:max_work, compare)

    assert String.split(before.text) == List.duplicate("100000", 256)
    assert {:ok, ^report} = with_allowance(:max_work, work, compare)

    assert {:error,
            {:resource_limit_exceeded, %{stage: :limits, operation: :compare, message: message}}} =
             with_allowance(:max_work, work - 1, compare)

    assert message =~ "max_work"
  end

  defp digits(operations, height \\ 100) do
    font = %{
      "Subtype" => {:name, "Type1"},
      "BaseFont" => {:name, "Courier"},
      "FirstChar" => 48,
      "LastChar" => 49,
      "Widths" => [600, 600]
    }

    document("BT /F 30 Tf 10 30 Td #{operations} ET", %{
      "MediaBox" => [0, 0, 200, height],
      "Resources" => %{"Font" => %{"F" => font}}
    })
  end

  test "thin table rules remain visible and fractional clips include the edge pixels" do
    body = "1 0 0 rg 0.75 0 0.5 2 re f 2.75 0 0.5 2 re W n 0 0 1 rg 0 0 4 2 re f"
    assert {:ok, %{data: pixels}} = Render.page(document(body), 1, dpi: 72, format: :rgba)
    assert pixels == :binary.copy(@white <> @red <> @blue <> @blue, 2)
  end

  test "thin solid strokes snap to one device pixel in each orientation" do
    pdf = document("0.5 w 1 0 0 RG 0 1.25 m 4 1.25 l S 0 0 1 RG 2 2 m 2 0 l S")
    assert {:ok, %{data: pixels}} = Render.page(pdf, 1, dpi: 72, format: :rgba)
    assert pixels == @white <> @white <> @blue <> @white <> @red <> @red <> @blue <> @red
  end

  test "a transformed clip ends at Q and a transformed Form clips to its own box" do
    body = "q 1 0 0 1 1 0 cm 0 0 1 2 re W n 1 0 0 rg -1 0 4 2 re f Q /X Do"

    stream =
      {%{"Subtype" => {:name, "Form"}, "BBox" => [0, 0, 1, 2], "Matrix" => [1, 0, 0, 1, 2, 0]},
       "0 0 1 rg -2 0 6 2 re f"}

    assert {:ok, %{data: pixels}} =
             Render.page(document(body, %{}, stream), 1, dpi: 72, format: :rgba)

    assert pixels == :binary.copy(@white <> @red <> @blue <> @white, 2)
  end

  test "an isolated transparency group composites overlapping marks before applying opacity" do
    form = %{
      "Subtype" => {:name, "Form"},
      "BBox" => [0, 0, 4, 2],
      "Group" => %{"S" => {:name, "Transparency"}, "I" => true}
    }

    resources = %{"XObject" => %{"X" => ref(7)}, "ExtGState" => %{"Half" => %{"ca" => 0.5}}}
    stream = {form, "1 0 0 rg 0 0 3 2 re f 1 0 3 2 re f"}
    pdf = document("/Half gs /X Do", %{"Resources" => resources}, stream)

    assert {:ok, %{data: pixels}} =
             Render.page(pdf, 1, dpi: 72, format: :rgba, background: :transparent)

    assert pixels == :binary.copy(<<255, 0, 0, 128>>, 8)
  end

  @multiply %{"BM" => {:name, "Multiply"}}
  @screen %{"BM" => {:name, "Screen"}}
  @group %{"S" => {:name, "Transparency"}, "CS" => {:name, "DeviceRGB"}}
  @black <<0, 0, 0, 255>>

  @tag :tmp_dir
  test "clipped paint, ordinary forms and isolated groups blend into the same parent", %{
    tmp_dir: dir
  } do
    red = "1 0 0 rg 0 0 4 2 re f "
    blue = "0 0 1 rg 0 0 4 2 re f "
    form = %{"Subtype" => {:name, "Form"}, "BBox" => [0, 0, 4, 2]}
    group = Map.put(form, "Group", Map.put(@group, "I", true))
    resources = %{"ExtGState" => %{"M" => @multiply}, "XObject" => %{"X" => ref(7)}}
    options = %{"Group" => @group, "Resources" => resources}

    for {body, extra} <- [
          {"/M gs " <> blue, nil},
          {"0 0 4 2 re W n /M gs " <> blue, nil},
          {"/M gs /X Do", {form, blue}},
          {"/X Do", {form, "/M gs " <> blue}},
          {"/M gs /X Do", {group, blue}}
        ] do
      pdf = document(red <> body, options, extra)
      path = Path.join(dir, "blend.pdf")
      File.write!(path, pdf)
      expected = :binary.copy(@black, 8)
      assert {:ok, %{data: ^expected}} = Render.page_file(path, 1, dpi: 72, format: :rgba)

      assert {:ok, %{data: ^expected}} =
               Render.contact_sheet(pdf, pages: [1], columns: 1, width: 4, format: :rgba)

      assert {:ok, png} = Render.page(pdf, 1, dpi: 72)

      PdfVisualCompare.assert_preview!(png, %{
        width: 4,
        height: 2,
        pixels: :binary.copy(<<0, 0, 0>>, 8)
      })
    end
  end

  test "nested clips preserve normal paint around blends and restore the previous transform" do
    options = %{"Resources" => %{"ExtGState" => %{"M" => @multiply}}}

    body = """
    1 0 0 rg 0 0 4 2 re f
    q 0 0 3 2 re W n 1 0 0 1 1 0 cm
    q 0 0 3 2 re W* n 0 1 0 rg -1 0 4 2 re f
    q /M gs 0 0 1 rg -1 0 4 2 re f Q
    0 0 1 rg 1 0 1 2 re f Q
    1 1 1 rg -1 0 1 2 re f Q
    0 0 1 rg 3 0 1 1 re f
    """

    assert {:ok, %{data: pixels}} =
             Render.page(document(body, options), 1, format: :rgba, dpi: 72)

    assert pixels == @white <> @black <> @blue <> @red <> @white <> @black <> @blue <> @blue
  end

  test "isolation keeps inner blends local and applies the invoking opacity once" do
    form = %{
      "Subtype" => {:name, "Form"},
      "BBox" => [0, 0, 4, 2],
      "Group" => Map.put(@group, "I", true)
    }

    modes = %{"Half" => Map.put(@multiply, "ca", 0.5), "S" => @screen}
    resources = %{"XObject" => %{"X" => ref(7)}, "ExtGState" => modes}
    stream = {form, "/S gs 0 0 1 rg 0 0 3 2 re f 1 0 3 2 re f"}
    pdf = document("1 0 0 rg 0 0 4 2 re f /Half gs /X Do", %{"Resources" => resources}, stream)
    assert {:ok, %{data: pixels}} = Render.page(pdf, 1, dpi: 72, format: :rgba)
    # Half alpha covers 128 of the 255 red levels, even where both marks overlap.
    assert pixels == :binary.copy(<<127, 0, 0, 255>>, 8)
  end

  test "the first blend sees transparency before the page is placed on the selected background" do
    for group <- [%{}, %{"Group" => @group}],
        mode <- [@screen, %{"BM" => {:name, "Difference"}}] do
      opts = Map.put(group, "Resources", %{"ExtGState" => %{"B" => mode}})
      pdf = document("/B gs 0 0 1 rg 0 0 2 2 re f", opts)

      for {background, blank} <- [
            {:white, @white},
            {:transparent, <<0, 0, 0, 0>>},
            {"#ff0000", @red}
          ] do
        expected = :binary.copy(@blue <> @blue <> blank <> blank, 2)

        assert {:ok, %{data: ^expected}} =
                 Render.page(pdf, 1, dpi: 72, format: :rgba, background: background)

        assert {:ok, %{data: ^expected}} =
                 Render.contact_sheet(pdf,
                   pages: [1],
                   width: 4,
                   columns: 1,
                   format: :rgba,
                   background: background
                 )
      end

      assert {:ok, %{data: crop}} =
               Render.page(pdf, 1, region: [0, 0, 3.5, 2], dpi: 72, format: :rgba)

      assert crop == :binary.copy(@blue <> @blue <> @white <> @white, 2)
    end
  end

  test "highlight annotations and comparison overlays keep the underlying black marks" do
    black = document("0 0 100 100 re f", %{"MediaBox" => [0, 0, 100, 100]})

    assert {:ok, highlighted} =
             NativeElixirPdfUtilities.Annotations.add(black, 1, %{
               type: :highlight,
               rect: [20, 20, 80, 80],
               color: [1, 1, 0]
             })

    assert {:ok, %{data: rgba}} = Render.page(highlighted, 1, dpi: 72, format: :rgba)
    assert binary_part(rgba, 4 * 5050, 4) == @black

    page = fn x ->
      document("0 g 80 20 40 60 re f #{x} 20 40 60 re f", %{"MediaBox" => [0, 0, 200, 100]})
    end

    assert {:ok, %{pdf: overlay}} =
             Compare.compare(page.(10), page.(150),
               mode: :visual,
               include_pdf: true,
               presentation: :overlay,
               summary: false,
               pages: :changed
             )

    assert {:ok, %{width: 595, data: rgba}} = Render.page(overlay, 1, dpi: 72, format: :rgba)
    assert binary_part(rgba, 4 * (595 * 200 + 297), 4) == @black
    assert <<r, g, b, 255>> = binary_part(rgba, 4 * (595 * 200 + 486), 4)
    assert_in_delta r, 5, 1
    assert_in_delta g, 231, 1
    assert_in_delta b, 246, 1
  end

  test "every clipped blend and the isolated page are admitted before rasterization" do
    opts = %{"Resources" => %{"ExtGState" => %{"M" => @multiply}}}
    pdf = document("0 0 4 2 re W n /M gs 0 0 4 2 re f 0 0 4 2 re f", opts)
    draw = fn -> Render.page(pdf, 1, dpi: 72, format: :rgba) end
    # Canvas, two fills, two clips, two blends and the isolated page.
    assert {{:ok, image}, 64} = ResourceBudget.measure_operation(:max_raster_work, draw)
    assert {:ok, ^image} = with_raster_allowance(64, draw)

    assert {:error, {:resource_limit_exceeded, %{message: message}}} =
             with_raster_allowance(63, draw)

    assert message =~ "max_raster_work"
    assert {:ok, ^image} = draw.()

    # Four nested clips on one fill need four masks, with no extra passes
    # for the definitions of the inner clips.
    nested = String.duplicate("0 0 4 2 re W n ", 4) <> "/M gs 0 0 4 2 re f"
    pdf = document(nested, opts)

    assert {{:ok, ^image}, 64} =
             ResourceBudget.measure_operation(:max_raster_work, fn ->
               Render.page(pdf, 1, dpi: 72, format: :rgba)
             end)
  end

  @tag :browser_parity
  test "an isolated page with Screen and clipped Multiply matches Chromium and Poppler" do
    # Compositing and Blending Level 1, CR 2015-01-13 §§8–10.
    resources = %{"ExtGState" => %{"M" => @multiply, "S" => @screen}}

    pdf =
      document(
        """
        1 0 0 rg 48 0 144 48 re f
        /S gs 0 0 1 rg 0 0 96 48 re f
        96 0 48 48 re W n /M gs 96 0 96 48 re f
        """,
        %{"MediaBox" => [0, 0, 192, 48], "Group" => @group, "Resources" => resources}
      )

    assert {:ok, single} = NativeElixirPdfUtilities.Transform.pick_pages(pdf, [1])

    stats =
      PdfVisualCompare.assert_browser_match!(
        Paths.fixture("html_to_pdf/browser_parity/preview_blend_backdrop.html"),
        # Chromium prints the two blend layers as flat blue. Its print-media
        # compositor preserves both blends in this single 192 × 48 pt scene.
        compositor_reference: :png,
        render_opts: [page_size: {192, 48}, margin: 0],
        native_renderer: fn _, _ -> {:ok, single} end,
        max_changed_ratio: 0.01,
        max_average_delta: 0.01
      )

    assert {:ok, png} = Render.page(single, 1, dpi: 72)

    for engine <- ["native", "chromium"] do
      reference = PdfVisualCompare.read_ppm!(Path.join(stats.artifact_dir, engine <> "-1.ppm"))

      for {x, expected} <- [
            {24, <<0, 0, 255>>},
            {72, <<255, 0, 255>>},
            {120, <<0, 0, 0>>},
            {168, <<255, 0, 0>>}
          ] do
        assert binary_part(reference.pixels, 3 * (24 * 192 + x), 3) == expected
      end

      PdfVisualCompare.assert_preview!(png, reference)
    end
  end

  test "only selected streams are painted and malformed or unsupported content fails explicitly" do
    for {body, stream, reason} <- [
          {"Q", nil, :invalid_pdf_input},
          {"/X Do", {%{"Subtype" => {:name, "PS"}}, ""}, :unsupported_pdf_feature},
          {"/X Do", {%{"Subtype" => {:name, "Form"}, "OC" => %{}}, ""}, :unsupported_pdf_feature},
          {"/OC /Draft BDC EMC", nil, :unsupported_pdf_feature},
          {"/X Do", {%{"Subtype" => {:name, "Form"}, "BBox" => [0, 0, 1, 1]}, "/X Do"},
           :invalid_pdf_input},
          {"/X Do", {%{"Subtype" => {:name, "Form"}}, ""}, :invalid_pdf_input},
          {"/X Do",
           {%{
              "Subtype" => {:name, "Form"},
              "Group" => %{"S" => {:name, "Transparency"}, "K" => true}
            }, ""}, :unsupported_pdf_feature},
          {"/X Do", {%{"Subtype" => {:name, "Form"}, "Group" => 42}, ""}, :invalid_pdf_input},
          {"unknown", nil, :unsupported_pdf_feature}
        ] do
      pdf = document(body, %{}, stream)
      assert {:ok, [_]} = Render.pages(pdf, pages: [2])

      assert {:error, {^reason, %{source: source, message: message, operation: :pages}}} =
               Render.pages(pdf)

      assert source =~ "1"
      assert message != ""
    end
  end

  test "a password authenticates the input and exporting pixels requires extraction permission" do
    assert {:ok, protected} =
             HtmlToPdf.render("Private",
               encryption: [user_password: "read", owner_password: "owner", permissions: [:print]]
             )

    assert {:error, {_, %{stage: :encryption}}} = Render.page(protected, 1)

    assert {:error, {:unsupported_pdf_feature, %{stage: :permissions}}} =
             Render.thumbnail(protected, 1, password: "read")

    assert {:ok, <<137, "PNG", _::binary>>} = Render.thumbnail(protected, 1, password: "owner")
  end

  test "each visible paint shares the canvas allowance across direct and SVG previews" do
    # The page covers eight pixels at 72 DPI. A repeated mark adds another
    # eight regardless of whether it changes the final pixel values.
    for mark <- ["0 0 4 2 re f", "0 0 m 0 2 4 2 4 0 c f", "2 w 0 1 m 4 1 l S"],
        format <- [:rgba, :png] do
      pdf = document(String.duplicate(mark <> "\n", 8))
      draw = fn -> Render.page(pdf, 1, dpi: 72, format: format) end
      assert {{:ok, image}, 72} = ResourceBudget.measure_operation(:max_raster_work, draw)
      assert {:ok, ^image} = with_raster_allowance(72, draw)
      assert {:error, {:resource_limit_exceeded, diagnostic}} = with_raster_allowance(71, draw)
      assert diagnostic.operation == :page and diagnostic.module == Render
      assert diagnostic.stage == :limits and diagnostic.message =~ "max_raster_work"
    end
  end

  test "transforms, partial coverage and nested paints use device pixels" do
    form = %{"Subtype" => {:name, "Form"}, "BBox" => [0, 0, 4, 2]}
    paints = String.duplicate("0 0 4 2 re f ", 3)

    for {pdf, expected} <- [
          {document("-0.2 0 0.1 1 re f"), 9},
          {document("0 0 1 1 re f 10 10 2 2 re f"), 9},
          {document("0 2 -3 0 2 0 cm 0 0 1 1 re f"), 12},
          {document("0 0 4 2 re W n " <> paints), 40},
          {document("/X Do", %{}, {form, paints}), 40},
          {document("0 0 4 2 re B"), 24}
        ] do
      assert {{:ok, _}, ^expected} =
               ResourceBudget.measure_operation(:max_raster_work, fn ->
                 Render.page(pdf, 1, dpi: 72)
               end)
    end

    assert {:error, {:resource_limit_exceeded, %{operation: :pages}}} =
             with_raster_allowance(31, fn -> Render.pages(document(), dpi: 72) end)
  end

  defp with_raster_allowance(amount, draw) do
    with_allowance(:max_raster_work, amount, draw)
  end

  defp with_allowance(key, amount, draw) do
    NativeElixirPdfUtilities.Operation.run(__MODULE__, :preview, fn ->
      remaining = ResourceBudgetValidator.remaining(key)
      :ok = ResourceBudgetValidator.reserve(key, remaining - amount, :limits)
      draw.()
    end)
  end

  defp document(body \\ "1 0 0 rg -4 -4 12 12 re f", opts \\ %{}, extra \\ nil) do
    page = %{"Type" => {:name, "Page"}, "Parent" => ref(2), "MediaBox" => [0, 0, 4, 2]}
    resources = if extra, do: %{"XObject" => %{"X" => ref(7)}}, else: %{}
    first = Map.merge(page, %{"Contents" => ref(5), "Resources" => resources}) |> Map.merge(opts)

    objects = [
      {1, 0, {:value, %{"Type" => {:name, "Catalog"}, "Pages" => ref(2)}}},
      {2, 0, {:value, %{"Type" => {:name, "Pages"}, "Kids" => [ref(3), ref(4)], "Count" => 2}}},
      {3, 0, {:value, first}},
      {4, 0, {:value, Map.put(page, "Contents", ref(6))}},
      {5, 0, {:stream, %{}, body}},
      {6, 0, {:stream, %{}, "0 0 1 rg -4 -4 12 12 re f"}}
    ]

    objects =
      case extra do
        nil -> objects
        {dict, data} -> objects ++ [{7, 0, {:stream, dict, data}}]
      end

    {:ok, pdf} = IncrementalWriter.write_document("%PDF-1.7\n", %{"Root" => ref(1)}, objects)
    pdf
  end

  defp ref(n), do: {:ref, {n, 0}}
end

defmodule NativeElixirPdfUtilities.RenderLimitsTest do
  use ExUnit.Case, async: false

  alias NativeElixirPdfUtilities.{HtmlToPdf, Limits, Render}
  alias NativeElixirPdfUtilities.HtmlToPdf.PdfWriter

  test "an exact square preview fits the last available pixel" do
    limits = Limits.effective()
    on_exit(fn -> Limits.install(limits) end)
    {:ok, pdf} = PdfWriter.render([%{size: {100.11, 100.11}, boxes: []}])
    Limits.install(%{limits | max_raster_pixels: 14_400})
    assert {:ok, %{width: 120, height: 120}} = Render.page(pdf, 1, width: 120, format: :rgba)
    Limits.install(%{limits | max_raster_pixels: 14_399})

    assert {:error,
            {:resource_limit_exceeded, %{stage: :limits, source: "page 1", message: message}}} =
             Render.page(pdf, 1, width: 120)

    assert message =~ "max_raster_pixels"
  end

  @tag :tmp_dir
  test "pixel limits identify the requested page, input file or contact sheet", %{tmp_dir: dir} do
    limits = Limits.effective()
    on_exit(fn -> Limits.install(limits) end)
    {:ok, pdf} = PdfWriter.render(List.duplicate(%{size: {20, 20}, boxes: []}, 2))
    path = Path.join(dir, "pages.pdf")
    File.write!(path, pdf)
    opts = [dpi: 72, format: :rgba]
    sheet = [columns: 2, width: 40, format: :rgba]

    for {limit, operation, args, source, label} <- [
          {399, :page, [pdf, 2, opts], "page 2", "page 2"},
          {399, :page_file, [path, 2, opts], path, "page 2"},
          {399, :thumbnail, [pdf, 1, [width: 20]], "page 1", "page 1"},
          {799, :pages, [pdf, [pages: [2, 1]] ++ opts], "page 1", "page 1"},
          {639, :contact_sheet, [pdf, sheet], "contact sheet", "contact sheet"},
          {1279, :contact_sheet, [pdf, sheet], "page 1", "preview layers"}
        ] do
      Limits.install(%{limits | max_raster_pixels: limit})

      assert {:error, {:resource_limit_exceeded, diagnostic}} = apply(Render, operation, args)
      assert diagnostic.reason == :resource_limit_exceeded and diagnostic.stage == :limits
      assert diagnostic.operation == operation and diagnostic.module == Render
      assert diagnostic.source == source
      assert diagnostic.message =~ label and diagnostic.message =~ "max_raster_pixels"
      refute diagnostic.message =~ "SVG"
      refute diagnostic.message =~ "PDF reader"
      if operation == :pages, do: assert(diagnostic.message =~ "400 required, 399 remaining")
    end

    Limits.install(%{limits | max_raster_pixels: 400})
    assert {:ok, %{width: 20, height: 20}} = Render.page_file(path, 2, opts)
    Limits.install(%{limits | max_raster_pixels: 800})
    assert {:ok, [_, _]} = Render.pages(pdf, opts)
    # The 40x16 sheet also needs one full-size clipping layer.
    Limits.install(%{limits | max_raster_pixels: 1280})
    assert {:ok, %{width: 40, height: 16}} = Render.contact_sheet(pdf, sheet)
  end

  test "preview limits apply to PDF operands independently of glyph design units" do
    limits = Limits.effective()
    on_exit(fn -> Limits.install(limits) end)

    text = %{
      type: :text,
      text: "ABC",
      x: 8,
      y: 12,
      font: "Helvetica",
      font_size: 36,
      color: {0, 0, 0}
    }

    page = fn box -> PdfWriter.render([%{size: {120, 64}, boxes: [box]}]) end
    assert {:ok, large} = page.(%{text | font_size: 1520})

    # The bundled Helvetica substitute's C reaches 1520 font units.
    for box <- [text, Map.merge(text, %{text_stroke_width: 1, text_stroke_color: text.color})] do
      Limits.install(limits)
      assert {:ok, pdf} = page.(box)
      assert {:ok, png} = Render.page(pdf, 1, dpi: 72)

      for magnitude <- [1520, 1519] do
        Limits.install(%{limits | max_numeric_magnitude: magnitude})
        assert {:ok, ^png} = Render.page(pdf, 1, dpi: 72)
        assert {:ok, ^png} = Render.thumbnail(pdf, 1, width: 120)
        assert {:ok, ^png} = Render.contact_sheet(pdf, width: 120)
      end
    end

    assert {:error, {:invalid_pdf_input, %{stage: :content, operation: :page, message: message}}} =
             Render.page(large, 1, dpi: 72)

    assert message =~ "Tf"
  end

  test "blank tiles share one output canvas including the gutters" do
    limits = Limits.effective()
    on_exit(fn -> Limits.install(limits) end)
    {:ok, pdf} = PdfWriter.render(List.duplicate(%{size: {20, 20}, boxes: []}, 8))
    draw = fn -> Render.contact_sheet(pdf, columns: 8, width: 216, format: :rgba) end
    Limits.install(%{limits | max_raster_work: 4320})
    assert {:ok, %{width: 216, height: 20}} = draw.()
    Limits.install(%{limits | max_raster_work: 4319})
    assert {:error, {:resource_limit_exceeded, %{operation: :contact_sheet}}} = draw.()
  end

  test "preview work is admitted before rasterization" do
    limits = Limits.effective()
    on_exit(fn -> Limits.install(limits) end)
    {:ok, pdf} = PdfWriter.render([%{size: {20, 20}, boxes: []}])
    Limits.install(%{limits | max_raster_work: 1599})
    assert {:error, {:resource_limit_exceeded, %{message: message}}} = Render.page(pdf, 1)
    assert message =~ "max_raster_work"
  end

  test "nested previews retain cumulative raster charges" do
    limits = Limits.effective()
    on_exit(fn -> Limits.install(limits) end)
    {:ok, pdf} = PdfWriter.render([%{size: {20, 20}, boxes: []}])
    Limits.install(%{limits | max_raster_work: 1600})
    owner = self()

    resolver = fn _ ->
      with {:ok, png} <- Render.page(pdf, 1) do
        send(owner, Render.page(pdf, 1, format: :rgba))
        {:ok, png}
      end
    end

    assert {:ok, _} =
             HtmlToPdf.render("<img src='a.png'>",
               asset_resolver: resolver,
               system_font_discovery: false
             )

    assert_received {:error, {:resource_limit_exceeded, %{message: message, operation: :page}}}
    assert message =~ "max_raster_work"
  end

  test "output bytes accrue across all pages for both encodings" do
    limits = Limits.effective()
    on_exit(fn -> Limits.install(limits) end)
    page = %{size: {20, 20}, boxes: []}
    {:ok, pdf} = PdfWriter.render([page, page])

    for {format, bytes} <- [png: nil, rgba: 40 * 40 * 4] do
      Limits.install(limits)
      {:ok, output} = Render.page(pdf, 1, format: format)
      Limits.install(%{limits | max_output_bytes: 2 * (bytes || byte_size(output)) - 1})
      assert {:ok, ^output} = Render.page(pdf, 1, format: format)

      assert {:error, {:resource_limit_exceeded, %{message: message}}} =
               Render.pages(pdf, format: format)

      assert message =~ "max_output_bytes"
    end
  end
end
