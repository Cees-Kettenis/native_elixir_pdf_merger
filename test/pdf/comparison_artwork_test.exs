defmodule NativeElixirPdfUtilities.ComparisonArtworkTest do
  use ExUnit.Case, async: true

  alias NativeElixirPdfUtilities.{Compare, HtmlToPdf, Render, Text}
  alias NativeElixirPdfUtilities.Compare.{Artwork, Geometry}
  alias NativeElixirPdfUtilities.Pdf.{IncrementalWriter, Reader}
  alias NativeElixirPdfUtilities.TestSupport.Paths
  alias NativeElixirPdfUtilities.Validators.TextValidator

  @options %{compare_layout: true, compare_images: true}
  @image %{
    "Subtype" => {:name, "Image"},
    "Width" => 1,
    "Height" => 1,
    "BitsPerComponent" => 8,
    "ColorSpace" => {:name, "DeviceRGB"}
  }

  @courier %{
    "Font" => %{
      "F" => %{
        "Subtype" => {:name, "Type1"},
        "BaseFont" => {:name, "Courier"},
        "FirstChar" => 48,
        "LastChar" => 49,
        "Widths" => [600, 600]
      }
    }
  }

  @tag :tmp_dir
  test "reversing overlapping text alone includes the page in a changed-only review", %{
    tmp_dir: dir
  } do
    black = "0 g BT /F 30 Tf 10 30 Td (PAID) Tj ET "
    white = "1 g BT /F 30 Tf 10.1 30 Td (PAID) Tj ET "
    hidden = document(black <> white, @courier)
    visible = document(white <> black, @courier)
    left = Path.join(dir, "hidden.pdf")
    right = Path.join(dir, "visible.pdf")
    File.write!(left, hidden)
    File.write!(right, visible)

    for mode <- [:strict, :visual] do
      opts = [
        mode: mode,
        position_tolerance: 0,
        include_pdf: true,
        summary: false,
        pages: :changed
      ]

      assert {:ok,
              %{
                complete?: true,
                changed?: true,
                warnings: [],
                pdf: review,
                changes: [%{type: :layout, subject: :paint_order}]
              }} =
               Compare.compare_files(left, right, opts)

      assert {:ok, text} = Text.extract(review)
      assert text =~ "Side by side"
      assert text =~ "PAID"
      assert {:ok, %{changed?: true}} = Compare.compare(visible, hidden, mode: mode)
      assert {:ok, %{changed?: false}} = Compare.compare(visible, visible, mode: mode)
    end

    assert {:ok, %{changed?: false}} = Compare.compare(visible, hidden, mode: :content)

    for other <- [
          "1 g BT /F 30 Tf 10 80 Td (PAID) Tj ET ",
          "q 1 g BT /F 30 Tf 3 Tr 10.1 30 Td (PAID) Tj ET Q "
        ] do
      assert {:ok, %{complete?: true, changed?: false}} =
               Compare.compare(
                 document(black <> other, @courier),
                 document(other <> black, @courier),
                 mode: :visual
               )
    end
  end

  test "a cover between painted digits is matched to the affected piece of the word" do
    resources = Map.put(@courier, "XObject", %{"White" => ref(5)})
    pdf = fn body -> document(body, resources, [{5, 0, {:stream, @image, <<255, 255, 255>>}}]) end
    parts = for {x, d} <- [{10, 1}, {22, 0}, {34, 0}], do: "BT /F 20 Tf #{x} 40 Td (#{d}) Tj ET "
    joined = Enum.join(parts)
    single = "BT /F 20 Tf 10 40 Td (100) Tj ET "
    split = "BT /F 20 Tf 10 40 Td [(1) (00)] TJ ET "

    for {x, i} <- [{10, 0}, {22, 1}, {34, 2}],
        cover <- ["q 1 g #{x} 30 12 40 re f Q ", "q 12 0 0 40 #{x} 30 cm /White Do Q "] do
      before = pdf.(List.insert_at(parts, i, cover) |> Enum.join())
      after_cover = pdf.(List.insert_at(parts, i + 1, cover) |> Enum.join())

      for {a, b} <- [{before, after_cover}, {after_cover, before}], mode <- [:strict, :visual] do
        assert {:ok,
                %{
                  complete?: true,
                  changes: [%{subject: :paint_order, original: %{rect: [left, _, right, _]}}]
                }} =
                 Compare.compare(a, b, mode: mode)

        assert left == x and right == x + 12
      end

      assert {:ok, %{changed?: false}} = Compare.compare(before, after_cover, mode: :content)
      assert {:ok, %{changed?: false}} = Compare.compare(pdf.(cover <> single), before)

      assert {:ok, %{changed?: false}} =
               Compare.compare(pdf.(joined <> cover), pdf.(split <> cover))

      assert {:ok, %{changed?: true}} = Compare.compare(pdf.(cover <> single), after_cover)
    end
  end

  test "a long split amount shares the comparison work budget" do
    alias NativeElixirPdfUtilities.Operation
    alias NativeElixirPdfUtilities.TestSupport.ResourceBudget
    alias NativeElixirPdfUtilities.Validators.ResourceBudgetValidator

    prefix = "BT /F 1 Tf 10 40 Td " <> String.duplicate("(0) Tj ", 100) <> "ET "
    cover = "q 1 g 70 39 1 2 re f Q "
    digit = "BT /F 1 Tf 70 40 Td (0) Tj ET "
    left = document(prefix <> cover <> digit, @courier)
    right = document(prefix <> digit <> cover, @courier)
    compare = fn -> Compare.compare(left, right) end

    assert {{:ok, %{changes: [%{subject: :paint_order}]}}, cost} =
             ResourceBudget.measure_operation(:max_work, compare)

    limited = fn limit ->
      Operation.run(__MODULE__, :compare, fn ->
        remaining = ResourceBudgetValidator.remaining(:max_work)
        :ok = ResourceBudgetValidator.reserve(:max_work, remaining - limit, :limits)
        compare.()
      end)
    end

    assert {:ok, %{changed?: true}} = limited.(cost)
    assert {:error, {:resource_limit_exceeded, %{message: message}}} = limited.(cost - 1)
    assert message =~ "max_work"
  end

  test "a cover with different operand boundaries affects only their shared digit" do
    a = "BT /F 20 Tf 10 40 Td (1) Tj ET "
    bc = "BT /F 20 Tf 22 40 Td (00) Tj ET "
    ab = "BT /F 20 Tf 10 40 Td (10) Tj ET "
    c = "BT /F 20 Tf 34 40 Td (0) Tj ET "

    for {x, changed} <- [{10, false}, {22, true}, {34, false}] do
      cover = "q 1 g #{x} 30 12 40 re f Q "
      left = document(a <> cover <> bc, @courier)
      right = document(ab <> cover <> c, @courier)

      for {first, second} <- [{left, right}, {right, left}] do
        assert {:ok, %{complete?: true, changed?: ^changed}} = Compare.compare(first, second)
      end
    end
  end

  test "changed-only reviews keep a covered final digit in a repeated number" do
    prefix = "BT /F 20 Tf 10 70 Td (100) Tj ET BT /F 20 Tf 10 40 Td (10) Tj ET "
    cover = "q 1 g 34 30 20 40 re f Q "
    digit = "BT /F 20 Tf 34 40 Td (0) Tj ET "
    visible = document(prefix <> cover <> digit, @courier)
    hidden = document(prefix <> digit <> cover, @courier)

    assert {:ok, %{changes: [%{subject: :paint_order}], pdf: review}} =
             Compare.compare(visible, hidden,
               include_pdf: true,
               mode: :visual,
               pages: :changed,
               summary: false
             )

    assert {:ok, text} = Text.extract(review)
    assert text =~ "Side by side"
    refute text =~ "0 changes"
  end

  test "invisible operands within a word do not create extra painted bounds" do
    hidden = "BT /F 20 Tf 10 40 Td (1) Tj 3 Tr (0) Tj 0 Tr (0) Tj ET "
    cover = "q 1 g 22 30 12 40 re f Q "

    assert {:ok, %{changed?: false}} =
             Compare.compare(
               document(cover <> hidden, @courier),
               document(hidden <> cover, @courier)
             )
  end

  test "overlapping fills distinguish one transparency group from two separate invocations" do
    a = "1 0 0 rg 0 0 70 60 re f "
    b = "1 0 0 rg 30 0 70 60 re f"
    form = %{"Subtype" => {:name, "Form"}, "BBox" => [0, 0, 100, 100]}
    group = Map.put(form, "Group", %{"S" => {:name, "Transparency"}, "I" => true})

    resources = %{
      "XObject" => %{"A" => ref(5), "B" => ref(6)},
      "ExtGState" => %{"Half" => %{"ca" => 0.5}}
    }

    combined = document("/Half gs /A Do", resources, [{5, 0, {:stream, group, a <> b}}])
    plain = document("/Half gs /A Do", resources, [{5, 0, {:stream, form, a <> b}}])

    separate = fn first, second ->
      document("/Half gs /A Do /B Do", resources, [
        {5, 0, {:stream, group, first}},
        {6, 0, {:stream, group, second}}
      ])
    end

    split = separate.(a, b)

    empty_first =
      document("/Half gs /B Do /A Do", resources, [
        {5, 0, {:stream, group, a <> b}},
        {6, 0, {:stream, group, "q Q"}}
      ])

    assert {:ok, %{changed?: false, complete?: true}} = Compare.compare(combined, empty_first)

    # Keep the same position within each group but move the overlapping
    # fills apart. The other marks lie outside both fills.
    c = "1 0 0 rg 0 80 20 20 re f "
    d = "1 0 0 rg 80 80 20 20 re f "

    assert {:ok, %{changed?: true, complete?: true}} =
             Compare.compare(separate.(a <> b, c <> d), separate.(a <> d, c <> b))

    for revised <- [plain, split] do
      assert {:ok, %{changed?: true, complete?: true}} = Compare.compare(combined, revised)
    end
  end

  test "nested groups retain the invoking opacity for strokes, images and text" do
    group = %{
      "Subtype" => {:name, "Form"},
      "BBox" => [0, 0, 100, 100],
      "Group" => %{"S" => {:name, "Transparency"}, "I" => true}
    }

    make = fn opacity, body ->
      resources = %{
        "ExtGState" => %{"Outer" => %{"ca" => opacity}, "Inner" => %{"ca" => 0.5, "CA" => 0.5}},
        "Font" => %{"F" => %{"Subtype" => {:name, "Type1"}, "BaseFont" => {:name, "Helvetica"}}},
        "XObject" => %{"A" => ref(5), "B" => ref(6), "Im" => ref(7)}
      }

      document("q /Outer gs /A Do Q 1 1 5 5 re f", resources, [
        {5, 0, {:stream, group, "/Inner gs /B Do"}},
        {6, 0, {:stream, group, "/Inner gs " <> body}},
        {7, 0, {:stream, @image, <<255, 0, 0>>}}
      ])
    end

    for body <- [
          "10 10 80 80 re S",
          "80 0 0 80 10 10 cm /Im Do",
          "BT /F 12 Tf 10 10 Td (Hi) Tj ET"
        ] do
      assert {:ok, %{changed?: true, changes: [_]}} =
               Compare.compare(make.(0.25, body), make.(0.75, body))
    end

    assert {:ok, %{changed?: false}} =
             Compare.compare(make.(0, "BT /F 12 Tf (A) Tj ET"), make.(0, "BT /F 12 Tf (B) Tj ET"),
               mode: :visual
             )
  end

  test "unknown groups and optional marked content report unsupported visibility" do
    form = %{
      "Subtype" => {:name, "Form"},
      "BBox" => [0, 0, 100, 100],
      "Group" => %{"S" => {:name, "Unknown"}}
    }

    pdf =
      document("/A Do", %{"XObject" => %{"A" => ref(5)}}, [
        {5, 0, {:stream, form, "0 0 10 10 re f"}}
      ])

    assert {:ok, [%{warnings: [:unsupported_group]}]} = extract(pdf)

    layer = %{"Type" => {:name, "OCG"}, "Name" => {:string, "Overlay"}}
    properties = %{"Properties" => %{"Layer" => ref(5)}}
    marked = document("/OC /Layer BDC 0 0 10 10 re f EMC", properties, [{5, 0, {:value, layer}}])
    assert {:ok, [%{warnings: [:optional_content]}]} = extract(marked)
  end

  test "optional content attached to a form or image keeps the page for review" do
    for {dictionary, data} <- [
          {%{"Subtype" => {:name, "Form"}, "BBox" => [0, 0, 1, 1]}, "0 0 1 1 re f"},
          {@image, <<255, 0, 0>>}
        ] do
      make = fn off ->
        layer = %{"Type" => {:name, "OCG"}, "Name" => {:string, "Overlay"}}
        props = %{"OCGs" => [ref(6)], "D" => %{"OFF" => off}}

        document(
          "100 0 0 100 0 0 cm /Art Do",
          %{"XObject" => %{"Art" => ref(5)}},
          [
            {5, 0, {:stream, Map.put(dictionary, "OC", ref(6)), data}},
            {6, 0, {:value, layer}}
          ],
          %{"OCProperties" => props}
        )
      end

      for mode <- [:strict, :visual] do
        assert {:ok,
                %{complete?: true, changed?: true, warnings: [], changes: [change], pdf: review}} =
                 Compare.compare(make.([]), make.([ref(6)]),
                   mode: mode,
                   include_pdf: true,
                   pages: :changed,
                   summary: false
                 )

        assert %{action: :removed, original: %{page: 1}} = change
        assert {:ok, text} = Text.extract(review)
        assert text =~ "Side by side"
        refute text =~ "Partial comparison"
      end
    end
  end

  test "marked layers nest independently of graphics saves and ordinary tags" do
    body = """
    /OC /Outer BDC
      /Span BMC q 1 0 0 rg Q EMC
      /OC /Inner BDC 0 0 30 30 re f EMC
      40 0 30 30 re f
    EMC
    0 50 30 30 re f
    """

    visible = layered(body, %{})
    hide = layered(body, %{"OFF" => [ref(5)]})
    show_inner_only = layered(body, %{"BaseState" => {:name, "OFF"}, "ON" => [ref(6)]})
    assert {:ok, %{changes: [_, _], complete?: true}} = Compare.compare(visible, hide)
    assert {:ok, %{changed?: false, complete?: true}} = Compare.compare(hide, show_inner_only)

    assert {:ok, %{changes: [_], complete?: true}} =
             Compare.compare(visible, layered(body, %{"OFF" => [ref(6)]}))

    assert {:ok, %{changed?: false}} = Compare.compare(visible, hide, mode: :content)
  end

  test "hidden paint still sets the colour for subsequent visible paths" do
    body = "/OC /Outer BDC 1 0 0 rg 0 0 10 10 re f EMC 40 0 10 10 re f"
    hidden = layered(body, %{"OFF" => [ref(5)]})
    red = layered("1 0 0 rg 40 0 10 10 re f", %{})
    assert {:ok, %{complete?: true, changed?: false}} = Compare.compare(hidden, red)
  end

  test "layered text keeps its advance and visual mode skips hidden words" do
    body = "BT /F 10 Tf 10 50 Td /OC /Outer BDC (ONE) Tj EMC ( TWO) Tj ET"
    a = layered(body, %{})
    b = layered(body, %{"OFF" => [ref(5)]})
    assert {:ok, %{changed?: true, complete?: true}} = Compare.compare(a, b)

    assert {:ok, %{changes: [%{type: :text, action: :removed, original: %{text: "ONE"}}]}} =
             Compare.compare(a, b, mode: :visual)

    assert {:ok, %{changed?: false}} = Compare.compare(a, b, mode: :content)
  end

  test "membership policies and expressions affect only the artwork they control" do
    body = "/OC /Member BDC 0 0 20 20 re f EMC"
    off = %{"OFF" => [ref(6)]}

    for {policy, changed} <- [
          {"AnyOn", false},
          {"AllOn", true},
          {"AnyOff", true},
          {"AllOff", false}
        ] do
      membership = %{"P" => {:name, policy}, "OCGs" => [ref(5), ref(6)]}

      assert {:ok, %{changed?: ^changed, complete?: true}} =
               Compare.compare(layered(body, %{}, membership), layered(body, off, membership))
    end

    for membership <- [
          %{"OCGs" => ref(6)},
          %{
            "P" => {:name, "AllOff"},
            "OCGs" => [ref(5)],
            "VE" => [{:name, "Or"}, [{:name, "Not"}, ref(5)], [{:name, "And"}, ref(5), ref(6)]]
          }
        ] do
      assert {:ok, %{changes: [%{action: :removed}], complete?: true}} =
               Compare.compare(layered(body, %{}, membership), layered(body, off, membership))
    end
  end

  test "a layer controls each invocation of a cached image without leaking to the next one" do
    layer = %{"Type" => {:name, "OCG"}, "Name" => {:string, "Logo"}}
    resources = %{"Properties" => %{"Layer" => ref(5)}, "XObject" => %{"Im" => ref(6)}}
    objects = [{5, 0, {:value, layer}}, {6, 0, {:stream, @image, <<255, 0, 0>>}}]
    catalog = %{"OCProperties" => %{"OCGs" => [ref(5)], "D" => %{"OFF" => [ref(5)]}}}
    body = "10 0 0 10 0 0 cm /OC /Layer BDC /Im Do EMC 1 0 0 1 3 0 cm /Im Do"
    a = document(body, resources, objects, catalog)
    b = document(String.replace(body, "/Im Do EMC", "EMC"), resources, objects, catalog)
    assert {:ok, %{complete?: true, changed?: false}} = Compare.compare(a, b)
    c = document(body, resources, objects, put_in(catalog, ["OCProperties", "D"], %{}))

    assert {:ok, %{complete?: true, changes: [%{type: :image, action: :added}]}} =
             Compare.compare(a, c)
  end

  test "viewer-dependent rules retain only the affected pages for manual review" do
    body = "/OC /Outer BDC 0 0 30 30 re f EMC"
    rule = %{"Event" => {:name, "View"}, "Category" => [{:name, "Zoom"}], "OCGs" => [ref(5)]}
    a = layered(body, %{})
    b = layered(body, %{"AS" => [rule]})

    assert {:ok,
            %{
              complete?: false,
              warnings: [%{reason: :optional_content, page: 1, source: :revised}],
              pdf: review
            }} =
             Compare.compare(a, b, include_pdf: true, pages: :changed, summary: false)

    assert {:ok, text} = Text.extract(review)
    assert text =~ "Side by side"
    assert text =~ "Partial comparison"

    for other <- [
          Map.delete(rule, "OCGs"),
          Map.put(rule, "Event", {:name, "Print"}),
          Map.put(rule, "OCGs", [ref(6)])
        ] do
      assert {:ok, %{complete?: true, changed?: false}} =
               Compare.compare(a, layered(body, %{"AS" => [other]}))
    end
  end

  defp layered(body, config, membership \\ %{}) do
    layer = %{"Type" => {:name, "OCG"}, "Name" => {:string, "Repeated name"}}
    props = %{"OCGs" => [ref(5), ref(6)], "D" => config}

    resources = %{
      "Properties" => %{"Outer" => ref(5), "Inner" => ref(6), "Member" => ref(7)},
      "Font" => %{"F" => %{"Subtype" => {:name, "Type1"}, "BaseFont" => {:name, "Helvetica"}}}
    }

    document(
      body,
      resources,
      [
        {5, 0, {:value, layer}},
        {6, 0, {:value, layer}},
        {7, 0, {:value, Map.put(membership, "Type", {:name, "OCMD"})}}
      ],
      %{"OCProperties" => props}
    )
  end

  test "nested form boxes clip repeated fills in page space and restore the caller" do
    render = fn edge ->
      form = %{
        "Subtype" => {:name, "Form"},
        "BBox" => [0, 0, edge, 100],
        "Resources" => %{"XObject" => %{"Child" => ref(6)}}
      }

      child = %{"Subtype" => {:name, "Form"}, "BBox" => [0, 0, 100, 100]}

      document(
        "/Fm Do q 0 1 -1 0 100 0 cm /Fm Do Q 95 95 4 4 re f",
        %{"XObject" => %{"Fm" => ref(5)}},
        [
          {5, 0, {:stream, form, "/Child Do"}},
          {6, 0, {:stream, child, "25 25 60 50 re f"}}
        ]
      )
    end

    full = render.(100)

    for mode <- [:strict, :visual] do
      assert {:ok, %{changed?: false, complete?: true}} =
               Compare.compare(full, render.(90), mode: mode)

      assert {:ok, %{changes: [%{action: :removed}, %{action: :removed}], complete?: true}} =
               Compare.compare(full, render.(20), mode: mode)

      assert {:ok, %{changed?: true, complete?: true}} =
               Compare.compare(full, render.(50), mode: mode)
    end

    assert {:ok, %{changed?: false}} = Compare.compare(full, render.(20), mode: :content)
  end

  test "unresolved form clips retain the affected page in a changed-only review" do
    form = %{"Subtype" => {:name, "Form"}, "BBox" => [0, 0, 5, 5]}

    draw = fn matrix, content ->
      resources = %{
        "XObject" => %{"Fm" => ref(5), "Image" => ref(6)},
        "Font" => %{"F" => %{"Subtype" => {:name, "Type1"}, "BaseFont" => {:name, "Helvetica"}}}
      }

      document("/Fm Do", resources, [
        {5, 0, {:stream, Map.put(form, "Matrix", matrix), content}},
        {6, 0, {:stream, @image, <<1, 2, 3>>}}
      ])
    end

    for content <- ["10 0 0 10 0 0 cm /Image Do", "BT /F 12 Tf (A) Tj ET", "0 0 m 10 10 l S"] do
      assert {:ok, [%{warnings: [:form_clip]}]} = extract(draw.([1, 0, 0, 1, 0, 0], content))
    end

    a = draw.([1, 1, 0, 1, 0, 0], "1 1 1 1 re f")
    b = draw.([1, 1, 0, 1, 0, 0], "1 1 1 1 re F")

    assert {:ok, %{complete?: false, changed?: false, warnings: warnings, pdf: pdf}} =
             Compare.compare(a, b, include_pdf: true, pages: :changed, summary: false)

    assert [
             %{source: :original, page: 1, reason: :form_clip},
             %{source: :revised, page: 1, reason: :form_clip}
           ] = warnings

    assert {:ok, text} = Text.extract(pdf)
    assert text =~ "Side by side"
    assert text =~ "Partial comparison"
  end

  test "an inline image and a shared nested XObject match across encoding, translation and scale" do
    content = """
    1 2 3 4 re f
    q 10 0 0 20 10 30 cm /Group Do Q
    q 30 0 0 60 5 10 cm /Group Do Q
    BI /W 1 /H 1 /BPC 8 /CS /RGB /F /AHx ID 010203> EI
    BI /W 1 /H 1 /BPC 8 /CS /RGB /F /AHx ID 010204> EI
    """

    group = %{
      "Subtype" => {:name, "Form"},
      "BBox" => [0, 0, 1, 1],
      "Resources" => %{
        "XObject" => %{"Logo" => ref(6)},
        "ColorSpace" => %{"LogoSpace" => {:name, "DeviceRGB"}}
      }
    }

    image =
      Map.merge(@image, %{
        "Filter" => {:name, "FlateDecode"},
        "ColorSpace" => {:name, "LogoSpace"}
      })

    pdf =
      document(content, %{"XObject" => %{"Group" => ref(5)}}, [
        {5, 0, {:stream, group, "/Logo Do"}},
        {6, 0, {:stream, image, :zlib.compress(<<1, 2, 3>>)}}
      ])

    assert {:ok, [page]} = extract(pdf)
    assert page.warnings == []
    assert [first, second, inline, replaced] = page.images
    assert first.rect == [10, 50, 20, 70]
    assert second.rect == [5, 30, 35, 90]
    assert first.paint_index == 1
    assert second.paint_index == 2
    assert first.key == second.key
    assert inline.key == first.key
    assert inline.key != replaced.key
    refute inline.encoded?

    assert {:ok, [%{images: [], vectors: [_]}]} =
             extract(pdf, %{@options | compare_images: false})

    assert {:ok, [%{vectors: [], images: [_, _, _, _]}]} =
             extract(pdf, %{@options | compare_layout: false})
  end

  test "stencil color, image reflection and mask samples affect the fingerprint" do
    content = """
    /Logo Do
    1 0 0 rg /Logo Do
    -1 0 0 1 1 0 cm /Logo Do
    """

    mask =
      @image
      |> Map.delete("ColorSpace")
      |> Map.merge(%{"BitsPerComponent" => 1, "ImageMask" => true})

    images =
      for bytes <- [<<0>>, <<128>>] do
        pdf =
          document(content, %{"XObject" => %{"Logo" => ref(5)}}, [{5, 0, {:stream, mask, bytes}}])

        assert {:ok, [page]} = extract(pdf)
        assert Enum.uniq_by(page.images, & &1.rect) == [hd(page.images)]
        page.images
      end

    assert images |> List.flatten() |> Enum.uniq_by(& &1.key) |> length() == 6
  end

  test "explicit and implicit closing segments contribute both miter joins" do
    near = "0 0 1 rg 48 76 4 2 re f "
    far = "0 0 1 rg 111 40 4 2 re f "

    for operator <- ["s", "b", "b*", "h S", "50 70 l s", "50 70 l h S"] do
      path = "q 1 0 0 RG 1 0 0 rg 10 w 0 j 50 70 m 80 20 l 20 20 l #{operator} Q "

      for mode <- [:strict, :visual] do
        assert {:ok, %{changes: [%{subject: :paint_order}]}} =
                 Compare.compare(document(path <> near), document(near <> path), mode: mode)

        assert {:ok, %{changed?: false, complete?: true}} =
                 Compare.compare(document(path <> far), document(far <> path), mode: mode)
      end

      form = %{"Subtype" => {:name, "Form"}, "BBox" => [0, 0, 140, 75]}

      assert {:ok, [%{warnings: [:form_clip]}]} =
               extract(
                 document("/Fm Do", %{"XObject" => %{"Fm" => ref(5)}}, [
                   {5, 0, {:stream, form, path}}
                 ])
               )
    end
  end

  test "miter tips affect clipping and stacking until the join is beveled" do
    stroke = "q 1 0 0 RG 10 w 0 j 20 20 m 50 70 l 80 20 l S Q "
    fill = "q 0 0 1 rg 48 76 4 2 re f Q "

    form = fn edge ->
      attr = %{"Subtype" => {:name, "Form"}, "BBox" => [0, 0, 100, edge]}
      document("/Fm Do", %{"XObject" => %{"Fm" => ref(5)}}, [{5, 0, {:stream, attr, stroke}}])
    end

    for mode <- [:strict, :visual] do
      assert {:ok, %{changes: [%{subject: :paint_order}]}} =
               Compare.compare(document(stroke <> fill), document(fill <> stroke), mode: mode)

      assert {:ok, %{complete?: false, warnings: [%{source: :revised, reason: :form_clip}]}} =
               Compare.compare(form.(100), form.(75), mode: mode)

      assert {:ok, %{changed?: false, complete?: true}} =
               Compare.compare(
                 document("1.5 M " <> stroke <> fill),
                 document("1.5 M " <> fill <> stroke),
                 mode: mode
               )
    end

    red = "q 1 0 0 RG 10 w 1 J 20 50 m 40 50 l S Q "
    blue = "q 0 0 1 RG 10 w 1 J 48 58 m 80 58 l S Q "

    assert {:ok, %{changed?: false, complete?: true}} =
             Compare.compare(document(red <> blue), document(blue <> red))
  end

  test "paint order uses stroke coverage without changing placement or comparing invisible marks" do
    swap = fn setup, first, second ->
      red = "q 1 0 0 RG #{first} Q "
      blue = "q 0 0 1 RG #{second} Q "
      resources = %{"ExtGState" => %{"Clear" => %{"CA" => 0}}}
      {document(setup <> red <> blue, resources), document(setup <> blue <> red, resources)}
    end

    for {setup, first, second} <- [
          {"10 w ", "10 50 m 110 50 l S", "10 50 m 110 50 l S"},
          {"10 w ", "50 10 m 50 90 l S", "58 20 m 58 90 l S"},
          {"0 w ", "10 50 m 90 50 l S", "10 50 m 90 50 l S"},
          {"10 w 1 J ", "10 50 m 40 50 l S", "45 50 m 80 50 l S"},
          {"10 w 2 J ", "10 10 m 40 40 l S", "45 45 m 80 80 l S"},
          {"1 0 0 2 0 0 cm 5 w ", "10 25 m 90 25 l S", "20 29 m 90 29 l S"},
          {"10 w ", "10 50 m 90 50 l S", "20 51 40 10 re f"}
        ] do
      {a, b} = swap.(setup, first, second)

      for mode <- [:strict, :visual] do
        assert {:ok,
                %{
                  complete?: true,
                  changes: [
                    %{subject: :paint_order, original: %{page: 1, rect: [l, t, r, bottom]}}
                  ]
                }} = Compare.compare(a, b, mode: mode)

        assert l < r and t < bottom
      end

      assert {:ok, %{changed?: false}} = Compare.compare(a, b, mode: :content)
    end

    for {setup, second} <- [
          {"10 w ", "10 60 m 40 60 l S"},
          {"10 w ", "41 50 m 80 50 l S"},
          {"10 w ", "/Clear gs 10 50 m 40 50 l S"}
        ] do
      {a, b} = swap.(setup, "10 50 m 40 50 l S", second)
      assert {:ok, %{changed?: false, complete?: true}} = Compare.compare(a, b)
    end
  end

  test "vectors retain their shape and color independently of placement" do
    content = """
    S 10 20 m 10 50 l S
    q 2 w 0 G 10 20 m 10 50 l S Q
    10 20 30 40 re f
    0 g 30 20 50 40 re f
    1 0 0 rg 30 20 50 40 re f
    0 0 m 1 2 3 4 5 6 c 0 1 l h B
    """

    assert {:ok, [%{vectors: [vertical, heavy, a, b, red, curve]}]} = extract(document(content))
    assert vertical.rect == [10, 50, 10, 80]
    assert vertical.key != heavy.key
    assert a.key == b.key
    assert a.key != red.key
    assert curve.rect == [0, 94, 5, 100]
    assert curve.paint == "B"
  end

  test "equivalent fill aliases and line settings compare by effective stroke width" do
    content = """
    0 0 1 1 re f 0 0 1 1 re F
    20 10 m 30 40 l S
    1 w [] 0 d 20 10 m 30 40 l S
    1.0 w 20 10 m 30 40 l S
    2 0 0 2 0 0 cm 10 5 m 15 20 l S
    """

    assert {:ok, [%{vectors: [a, b, c, d, e, f]}]} = extract(document(content))
    assert a.key == b.key
    assert c.key == d.key and d.key == e.key
    assert e.rect == f.rect and e.key != f.key
    assert {:error, {:invalid_pdf_input, _}} = extract(document("[1 /X] 0 d"))
  end

  test "fully transparent paint does not activate a glyph mask" do
    resources = %{
      "Font" => %{"F" => %{"Subtype" => {:name, "Type1"}, "BaseFont" => {:name, "Helvetica"}}},
      "ExtGState" => %{"Zero" => %{"ca" => 0, "CA" => 0}}
    }

    for paint <- [
          "BT /F 28 Tf 2 Tr (A) Tj ET",
          "10 10 20 20 re f",
          "BI /W 1 /H 1 /BPC 8 /CS /RGB /F /AHx ID 010203> EI"
        ] do
      draw = fn word ->
        document("BT /F 28 Tf 7 Tr (#{word}) Tj ET /Zero gs #{paint}", resources)
      end

      assert {:ok, %{complete?: true, changed?: false}} =
               Compare.compare(draw.("USD"), draw.("EUR"), mode: :visual)
    end
  end

  test "visual comparison retains glyph masks only when later artwork uses them" do
    font = %{"Subtype" => {:name, "Type1"}, "BaseFont" => {:name, "Helvetica"}}

    draw = fn mode, word, tail ->
      document(
        "q BT /F 28 Tf #{mode} Tr 10 35 Td (#{word}) Tj ET #{tail}",
        %{"Font" => %{"F" => font}}
      )
    end

    for mode <- 4..7,
        paint <- [
          "0 0 100 100 re f",
          "BI /W 1 /H 1 /BPC 8 /CS /RGB /F /AHx ID 010203> EI",
          "BT /F 20 Tf 0 Tr (A) Tj ET"
        ] do
      tail = paint <> " 1 1 2 2 re f Q"
      a = draw.(mode, "USD", tail)
      b = draw.(mode, "EUR", tail)

      for comparison <- [:strict, :visual] do
        assert {:ok,
                %{
                  changed?: true,
                  complete?: false,
                  warnings: warnings,
                  changes: [%{type: :text, revised: %{page: 1, text: "EUR"}}]
                }} = Compare.compare(a, b, mode: comparison)

        assert [
                 %{source: :original, page: 1, reason: :text_clip},
                 %{source: :revised, page: 1, reason: :text_clip}
               ] = warnings
      end
    end

    for {mode, tail} <- [{3, "0 0 100 100 re f Q"}, {7, "Q 0 0 100 100 re f"}] do
      a = draw.(mode, "USD", tail)
      b = draw.(mode, "EUR", tail)
      assert {:ok, %{changed?: false, complete?: true}} = Compare.compare(a, b, mode: :visual)
      assert {:ok, %{changed?: true}} = Compare.compare(a, b)
    end
  end

  test "style changes keep their position within a word across operand boundaries" do
    assert {:ok, a} = HtmlToPdf.render("<span style='color:red'>1</span>234")
    assert {:ok, b} = HtmlToPdf.render("<span style='color:red'>123</span>4")

    for mode <- [:strict, :visual], ignore <- [true, false] do
      assert {:ok, %{changes: [%{action: :restyled, original: original, revised: revised}]}} =
               Compare.compare(a, b, mode: mode, ignore_whitespace: ignore)

      assert original.text == "1234" and revised.text == "1234"
      assert [%{offset: 0}, %{offset: 1}] = original.style.runs
      assert [%{offset: 0}, %{offset: 3}] = revised.style.runs
    end

    assert {:ok, %{changed?: false}} = Compare.compare(a, b, mode: :content)
    font = %{"Subtype" => {:name, "Type1"}, "BaseFont" => {:name, "Helvetica"}}

    draw = fn operand ->
      document("BT /F 12 Tf 1 0 0 rg #{operand} 0 g (4) Tj ET", %{"Font" => %{"F" => font}})
    end

    assert {:ok, %{changed?: false, complete?: true}} =
             Compare.compare(draw.("(123) Tj"), draw.("[(1)(2)(3)] TJ"))

    for text <- ["Å", "A\u030A"] do
      assert {:ok, pdf} = HtmlToPdf.render("<span style='color:red'>#{text}</span>23")
      assert {:ok, changed} = HtmlToPdf.render("<span style='color:red'>#{text}2</span>3")

      assert {:ok, %{changes: [%{original: %{style: %{runs: [_, %{offset: 2}]}}}]}} =
               Compare.compare(pdf, changed)
    end
  end

  test "glyph orientation survives equal bounds and equivalent text and page transforms" do
    font = %{
      "Subtype" => {:name, "Type1"},
      "BaseFont" => {:name, "Helvetica"},
      "FirstChar" => 65,
      "LastChar" => 67,
      "Widths" => [667, 667, 722]
    }

    draw = fn matrix ->
      document("BT /F 20 Tf #{matrix} (ABC) Tj ET", %{"Font" => %{"F" => font}})
    end

    normal = draw.("1 0 0 1 25 50 Tm")
    mirrored = draw.("-1 0 0 1 66.12 50 Tm")

    for mode <- [:strict, :visual] do
      assert {:ok, %{changes: [%{action: :restyled, original: a, revised: b}]}} =
               Compare.compare(normal, mirrored, mode: mode)

      assert Enum.zip(a.rect, b.rect) |> Enum.all?(fn {x, y} -> abs(x - y) < 0.0001 end)

      for transform <- ["0 1 -1 0 50 25 Tm", "1 0 0.2 1 25 50 Tm", "-100 Tz 66.12 50 Td"] do
        assert {:ok, %{changed?: true}} = Compare.compare(normal, draw.(transform), mode: mode)
      end

      assert {:ok, %{changed?: false}} =
               Compare.compare(mirrored, draw.("-100 Tz 66.12 50 Td"), mode: mode)

      assert {:ok, %{changed?: false}} = Compare.compare(normal, draw.("25.5 50 Td"), mode: mode)

      assert {:ok, %{changed?: true}} =
               Compare.compare(normal, draw.("25.5 50 Td"), mode: mode, position_tolerance: 0.4)
    end

    assert {:ok, %{changed?: false}} = Compare.compare(normal, mirrored, mode: :content)
  end

  test "line operators and indirect graphics state describe the same pen for paths and text" do
    pen = %{"LW" => ref(6), "LC" => 1, "LJ" => 2, "ML" => 3, "D" => ref(7)}
    font = %{"Subtype" => {:name, "Type1"}, "BaseFont" => {:name, "Helvetica"}}
    resources = %{"ExtGState" => %{"Pen" => ref(5)}, "Font" => %{"F" => font}}

    objects = [
      {5, 0, {:value, pen}},
      {6, 0, {:value, 4}},
      {7, 0, {:value, [ref(8), ref(9)]}},
      {8, 0, {:value, [ref(6), 3]}},
      {9, 0, {:value, 1}}
    ]

    for paint <- ["10 10 m 75 10 l 75 80 l S", "BT /F 32 Tf 1 Tr 10 30 Td (XY) Tj ET"] do
      font_resources = Map.take(resources, ["Font"])
      inline = document("4 w 1 J 2 j 3 M [4 3] 1 d " <> paint, font_resources)
      external = document("/Pen gs " <> paint, resources, objects)
      assert {:ok, pixels} = Render.page(inline, 1, format: :rgba)
      assert {:ok, ^pixels} = Render.page(external, 1, format: :rgba)

      for mode <- [:strict, :visual] do
        assert {:ok, %{changed?: false, complete?: true}} =
                 Compare.compare(inline, external, mode: mode)

        assert {:ok, %{changed?: true, complete?: true}} =
                 Compare.compare(external, document(paint, font_resources), mode: mode)
      end
    end
  end

  test "null graphics state entries leave the current stroke, fill and blend unchanged" do
    paint = "0.5 g 0 0 100 100 re f 1 0 0 rg 0 0 1 RG /Pen gs /G gs 10 10 80 80 re B"
    pen = %{"LW" => 4, "LC" => 1, "LJ" => 2, "D" => [[8, 6], 1], "CA" => 0.5, "ca" => 0.75}

    draw = fn initial, entries ->
      document(paint, %{"ExtGState" => %{"Pen" => initial, "G" => entries}}, [
        {5, 0, {:value, nil}}
      ])
    end

    reference = draw.(pen, %{})
    multiply = Map.put(pen, "BM", {:name, "Multiply"})
    assert {:ok, pixels} = Render.page(reference, 1, format: :rgba)
    assert {:ok, blended} = Render.page(draw.(multiply, %{}), 1, format: :rgba)
    refute blended.data == pixels.data

    for null <- [nil, ref(5)] do
      entries = Map.new(~w(Type LW LC LJ ML ca CA D BM Font), &{&1, null})
      pdf = draw.(pen, entries)
      assert {:ok, ^pixels} = Render.page(pdf, 1, format: :rgba)
      assert {:ok, ^blended} = Render.page(draw.(multiply, entries), 1, format: :rgba)

      for mode <- [:strict, :visual] do
        assert {:ok, %{changed?: false, complete?: true, warnings: []}} =
                 Compare.compare(reference, pdf, mode: mode)
      end

      changed = draw.(pen, Map.put(entries, "LW", 1))
      assert {:ok, %{changed?: true, complete?: true}} = Compare.compare(reference, changed)
      assert {:ok, narrower} = Render.page(changed, 1, format: :rgba)
      refute narrower.data == pixels.data
    end
  end

  test "null graphics entries consume work and invalid references still fail resolution" do
    alias NativeElixirPdfUtilities.TestSupport.ResourceBudget

    alias NativeElixirPdfUtilities.Validators.{
      PdfGraphicsValidator,
      PdfValidator,
      ResourceBudgetValidator
    }

    doc = %{objects: %{{5, 0} => %{value: nil}}}
    attributes = %{"LW" => ref(5), "Type" => nil}
    read = fn -> PdfGraphicsValidator.extended(doc, attributes, 1) end

    assert {{:ok, []}, 3} =
             ResourceBudget.measure(:max_work, fn ->
               PdfValidator.with_reader_budget(read)
             end)

    assert {:error, {:resource_limit_exceeded, %{stage: :limits, message: message}}} =
             PdfValidator.with_reader_budget(fn ->
               remaining = ResourceBudgetValidator.remaining(:max_work)
               :ok = ResourceBudgetValidator.reserve(:max_work, remaining - 2, :limits)
               read.()
             end)

    assert message =~ "max_work" and message =~ "object 5 0"

    pdf =
      document("/G gs", %{"ExtGState" => %{"G" => %{"LW" => ref(5)}}}, [{5, 0, {:value, ref(5)}}])

    for result <- [Render.page(pdf, 1), Compare.compare(pdf, document("q Q"))] do
      assert {:error, {:invalid_pdf_input, diagnostic}} = result
      assert diagnostic.stage == :resolution
      assert diagnostic.message =~ "cycle"
    end
  end

  test "device spaces, aliases and saved colors match direct fill and stroke operators" do
    resources = %{"ColorSpace" => %{"Ink" => ref(5)}}
    objects = [{5, 0, {:value, {:name, "DeviceCMYK"}}}]

    for {inline, selected} <- [
          {"1 0 0 RG 0.2 g", "/DeviceRGB CS 1 0 0 SC /DeviceGray cs 0.2 sc"},
          {"0 1 1 0 k 1 0 0 RG", "/Ink cs 0 1 1 0 scn /DeviceRGB CS 1 0 0 SCN"},
          {"0 0 0 1 k 0 G", "/Ink cs /DeviceGray CS"},
          {"0 1 0 rg", "1 0 0 rg q /Ink cs Q -1 2 0 sc"}
        ] do
      a = document(inline <> " 4 4 40 40 re B")
      b = document(selected <> " 4 4 40 40 re B", resources, objects)
      assert {:ok, pixels} = Render.page(a, 1, format: :rgba)
      assert {:ok, ^pixels} = Render.page(b, 1, format: :rgba)
      assert {:ok, %{changed?: false, complete?: true}} = Compare.compare(a, b)
    end

    for content <- ["/Pattern cs /Tile scn", "/Pattern CS /Tile SCN", "/G gs"] do
      assert {:ok, [%{warnings: [:unsupported_graphics]}]} =
               extract(
                 document(content, %{"ExtGState" => %{"G" => %{"BM" => {:name, "Multiply"}}}})
               )
    end
  end

  test "comparison and preview reject the same malformed stroke and color parameters" do
    operators = [
      "-1 w",
      "3 J",
      "1.5 j",
      "0 M",
      "[0 0] 0 d",
      "[-1 2] 1 d",
      "[2] -1 d",
      "1 d",
      "/DeviceRGB CS 1 SC"
    ]

    states = [
      %{"LW" => -1},
      %{"LC" => 3},
      %{"LJ" => 1.5},
      %{"ML" => 0},
      %{"D" => [[0, 0], 0]},
      %{"D" => [[-1, 2], 1]},
      %{"D" => [[2], -1]},
      %{"D" => [2, 0]},
      %{"D" => [[1]]},
      %{"Type" => {:name, "Image"}}
    ]

    instructions =
      Enum.map(operators, &{&1, %{}}) ++
        Enum.map(states, &{"/G gs", %{"ExtGState" => %{"G" => &1}}})

    for {content, resources} <- instructions do
      pdf = document(content <> " 10 10 m 70 10 l S", resources)

      for result <- [Render.page(pdf, 1), Compare.compare(pdf, document("q Q"))] do
        assert {:error,
                {:invalid_pdf_input, %{stage: :content, source: "page 1", message: message}}} =
                 result

        assert message != ""
      end
    end

    malformed = document("/G gs", %{"ExtGState" => %{"G" => %{"D" => [[{:name, "X"}], 0]}}})

    for result <- [Render.page(malformed, 1), Compare.compare(malformed, document("q Q"))] do
      assert {:error, {:invalid_pdf_input, %{source: "page 1", message: message}}} = result
      assert message =~ "number array"
    end

    assert {:error, {:invalid_pdf_input, %{source: "page 1", message: message}}} =
             Render.page(document("101 i"), 1)

    assert message =~ "/FL"
  end

  test "dash lengths and phase follow the pen transform only for visible outlines" do
    resources = %{
      "Font" => %{"F" => %{"Subtype" => {:name, "Type1"}, "BaseFont" => {:name, "Helvetica"}}},
      "ExtGState" => %{"Clear" => %{"CA" => 0}}
    }

    original = document("2 w [4 4] 2 d BT /F 28 Tf 1 Tr 10 35 Td (USD) Tj ET", resources)

    draw = fn scale, dash ->
      document(
        "#{scale} 0 0 2 0 0 cm 1 w #{dash} d BT /F 14 Tf 1 Tr 5 17.5 Td (USD) Tj ET",
        resources
      )
    end

    assert {:ok, %{changed?: false}} = Compare.compare(original, draw.(2, "[2 2] 1"))

    for dash <- ["[4 4] 1", "[2 2] 2"] do
      assert {:ok, %{changes: [%{action: :restyled}]}} = Compare.compare(original, draw.(2, dash))
    end

    assert {:ok, [page]} = extract(draw.(1, "[2 2] 1"))
    assert page.text_styles[0].line.dash_transform == [0.25, 1, 0]

    clear = fn width ->
      document("/Clear gs #{width} w BT /F 28 Tf 2 Tr 10 35 Td (USD) Tj ET", resources)
    end

    assert {:ok, %{changed?: false}} = Compare.compare(clear.(1), clear.(4), mode: :visual)
  end

  test "outlined glyphs use the transformed pen while filled glyphs ignore it" do
    font = %{"Subtype" => {:name, "Type1"}, "BaseFont" => {:name, "Helvetica"}}

    draw = fn state, mode ->
      document("#{state} BT /F 28 Tf #{mode} Tr 10 35 Td (USD) Tj ET", %{"Font" => %{"F" => font}})
    end

    for mode <- [1, 2, 5, 6], comparison <- [:strict, :visual] do
      thin = draw.("1 w", mode)
      thick = draw.("4 w", mode)

      assert {:ok, %{changes: [%{action: :restyled, revised: %{page: 1}}]}} =
               Compare.compare(thin, thick, mode: comparison)

      assert {:ok, %{changed?: false, complete?: true}} =
               Compare.compare(thin, draw.("q 4 w Q", mode), mode: comparison)

      assert {:ok, %{changed?: false}} = Compare.compare(thin, thick, mode: :content)
    end

    assert {:ok, %{changed?: false}} = Compare.compare(draw.("1 w", 0), draw.("4 w", 0))
    assert {:ok, [page]} = extract(draw.("2 0 0 3 0 0 cm 4 w", 1))
    assert page.text_styles[0].line["w"] == [8, 12, 0]
  end

  test "text styles follow non-empty physical operands and graphics scopes" do
    resources = %{
      "Font" => %{
        "F" => %{"Subtype" => {:name, "Type1"}, "BaseFont" => {:name, "ABCDEZ+Helvetica"}},
        "G" => %{"Subtype" => {:name, "TrueType"}, "Encoding" => {:name, "WinAnsiEncoding"}}
      }
    }

    content = """
    BT /F 12 Tf 0 1 0 rg [(x) () -120 (y)] TJ ET
    q 1 0 0 RG BT /G 14 Tf 1 Tr (z) Tj ET Q
    BT (a) Tj ET
    """

    assert {:ok, [%{text_styles: styles}]} = extract(document(content, resources))
    assert map_size(styles) == 4
    assert styles[0] == %{font: "Helvetica", fill: [0, 1, 0], stroke: nil}
    assert styles[0] == styles[1]

    assert styles[2] == %{
             font: nil,
             fill: nil,
             stroke: [1, 0, 0],
             line: %{"w" => [1.0, 1.0, 0.0], "J" => 0, "j" => 0, "M" => 10, "d" => [[], 0]}
           }

    assert styles[3] == styles[0]
  end

  test "paint order includes text operands, and strict comparison flags semantic overrides" do
    content = """
    /Span << /ActualText (replacement) >> BDC
    BT /F 10 Tf (a) Tj ET
    0 0 1 1 re f
    BT /F 10 Tf (b) Tj ET
    EMC
    """

    font = %{"Subtype" => {:name, "Type1"}, "BaseFont" => {:name, "Helvetica"}}
    pdf = document(content, %{"Font" => %{"F" => font}})
    assert {:ok, [page]} = extract(pdf, Map.put(@options, :mode, :strict))
    assert page.warnings == [:actual_text]
    assert page.text_paint_indices == %{0 => 0, 1 => 2}
    assert hd(page.vectors).paint_index == 1
    assert {:ok, [%{warnings: [:actual_text]}]} = extract(pdf, Map.put(@options, :mode, :content))
    assert {:ok, [%{warnings: []}]} = extract(pdf, Map.put(@options, :mode, :visual))
  end

  test "opaque image filters, optional content and clipping indicate uncertain appearance" do
    pdf = File.read!(Paths.fixture("pdf_page_content/encoded-scans-and-colour.pdf"))
    assert {:ok, [page]} = extract(pdf)
    assert :encoded_image in page.warnings
    assert Enum.any?(page.images, & &1.encoded?)

    assert {:ok, [%{warnings: [:unsupported_graphics]}]} =
             extract(document("/OC BMC 0 0 10 10 re W n EMC"))

    for content <- [
          "0 0 m 2 2 l W n",
          "0 0 1 1 re W n 0 0 2 2 re f",
          "/Gradient sh"
        ] do
      assert {:ok, [%{warnings: [:unsupported_graphics]}]} = extract(document(content))
    end
  end

  test "graphics state opacity affects text and vector marks under rectangular clips" do
    resources = %{
      "ExtGState" => %{
        "A" => %{"ca" => 0.5, "CA" => 0.25, "Font" => [ref(5), 12]},
        "B" => %{"ca" => 1},
        "Bad" => %{"ca" => 10}
      }
    }

    font = {5, 0, {:value, %{"Subtype" => {:name, "Type1"}, "BaseFont" => {:name, "Helvetica"}}}}

    pdf =
      document(
        """
        1 1 5 5 re f
        /A gs BT (a) Tj ET
        1 1 5 5 re f
        /B gs 0 0 10 10 re W n 1 1 5 5 re f
        """,
        resources,
        [font]
      )

    assert {:ok, [%{warnings: [], vectors: [a, b, c], text_styles: styles}]} = extract(pdf)
    assert a.key == c.key
    assert a.key != b.key
    assert styles[0].fill_opacity == 0.5
    assert styles[0].stroke_opacity == 0.25
    assert {:error, {:invalid_pdf_input, _}} = extract(document("/Bad gs", resources, [font]))
  end

  test "rejected operands, transforms and image attributes give diagnostics" do
    huge = String.duplicate("1000000000 0 0 1000000000 0 0 cm ", 34)

    for {content, message} <- [
          {"10 m", "numeric operands"},
          {huge <> "1000 1000 m", "numeric range"}
        ] do
      assert {:error, {:invalid_pdf_input, diagnostic}} = extract(document(content))
      assert diagnostic.message =~ message
      assert diagnostic.source == "page 1"
    end

    for attributes <- [
          %{"Width" => 0},
          %{"Filter" => 1},
          %{"Mask" => ref(5)},
          %{"ColorSpace" => {:name, "Missing"}}
        ] do
      pdf =
        document("/Im Do", %{"XObject" => %{"Im" => ref(5)}}, [
          {5, 0, {:stream, Map.merge(@image, attributes), <<1, 2, 3>>}}
        ])

      assert {:error, {:invalid_pdf_input, _}} = extract(pdf)
    end
  end

  defp extract(pdf, opts \\ @options) do
    assert {:ok, context} = Reader.read_validated(pdf)
    assert {:ok, pages} = Geometry.pages(context)
    assert {:ok, prepared} = TextValidator.prepare(context)
    Artwork.extract(prepared, pages, opts)
  end

  defp document(content, resources \\ %{}, objects \\ [], catalog \\ %{}) do
    page = %{
      "Type" => {:name, "Page"},
      "Parent" => ref(2),
      "MediaBox" => [0, 0, 100, 100],
      "Contents" => ref(4),
      "Resources" => resources
    }

    objects = [
      {1, 0, {:value, Map.merge(%{"Type" => {:name, "Catalog"}, "Pages" => ref(2)}, catalog)}},
      {2, 0, {:value, %{"Type" => {:name, "Pages"}, "Kids" => [ref(3)], "Count" => 1}}},
      {3, 0, {:value, page}},
      {4, 0, {:stream, %{}, content}}
      | objects
    ]

    assert {:ok, pdf} =
             IncrementalWriter.write_document("%PDF-1.7\n", %{"Root" => ref(1)}, objects)

    pdf
  end

  defp ref(number), do: {:ref, {number, 0}}
end
