defmodule NativeElixirPdfUtilities.FormsLimitsTest do
  use ExUnit.Case, async: false
  alias NativeElixirPdfUtilities.{Forms, HtmlToPdf, Limits}
  alias NativeElixirPdfUtilities.HtmlToPdf.{Font, FontCache}
  alias NativeElixirPdfUtilities.Pdf.{Reader, IncrementalWriter}
  alias NativeElixirPdfUtilities.TestSupport.ResourceBudget
  alias NativeElixirPdfUtilities.Validators.FormValidator

  @text_field "<input name=x value=ABC>"
  @list_box "<select name=x size=3><option>One</option><option>Two</option></select>"

  setup do
    limits = Limits.effective()
    on_exit(fn -> Limits.install(limits) end)
    :ok
  end

  test "field and appearance resource limits" do
    {:ok, pdf} = HtmlToPdf.render("<div><input name=\"a\"></div>")
    original = Limits.effective()
    Limits.install(%{original | max_input_bytes: byte_size(pdf) - 1})

    assert {:error, {:resource_limit_exceeded, %{stage: :limits, operation: :fill}}} =
             Forms.fill(pdf, %{"a" => "abc"})

    Limits.install(original)
    assert {:ok, _} = Forms.fill(pdf, %{"a" => "ab"})
    Limits.install(Map.put(Limits.effective(), :max_entries, 1))
    assert {:error, {:resource_limit_exceeded, _}} = HtmlToPdf.render("<div><input><input></div>")
  end

  test "a cold appearance font that exceeds the remaining work is a resource failure" do
    assert {:ok, pdf} = HtmlToPdf.render(@text_field, system_font_discovery: false)

    assert {{:ok, [_]}, read_work} =
             ResourceBudget.measure_operation(:max_work, fn -> Forms.fields(pdf) end)

    clear_font_cache()

    limits = Limits.effective()
    Limits.install(%{limits | max_work: read_work})
    assert_fill_limit(fn -> Forms.fill(pdf, %{"x" => "New"}) end, :max_work, :font)

    Limits.install(limits)
    assert {:ok, _} = Forms.fill(pdf, %{"x" => "New"})
  end

  test "fitting a text line or list row stops when its first width exceeds the work budget" do
    # Warm the same faces for measurement and fill. Unrelated entries can
    # evict a face during measurement and charge a one-off parse to that run.
    clear_font_cache()
    limits = Limits.effective()

    for {html, value, label} <- [{@text_field, "New", "New"}, {@list_box, "Two", "One"}] do
      assert {:ok, pdf} = HtmlToPdf.render(html, system_font_discovery: false)
      fill = fn -> Forms.fill(pdf, %{"x" => value}) end
      assert {:ok, filled} = fill.()

      assert {width, work} =
               ResourceBudget.measure_operation(:max_work, fn ->
                 {:ok, [_]} = Forms.fields(pdf)
                 {:ok, registry} = Font.load_registry(system_font_discovery: false)
                 {:ok, _, font} = Font.resolve("DejaVu Sans", 400, :normal, registry)
                 Font.text_width(label, font, 1.0)
               end)

      assert is_number(width) and width > 0
      Limits.install(%{limits | max_work: work - 1})
      assert_fill_limit(fill, :max_work, :layout)
      Limits.install(limits)
      assert {:ok, ^filled} = fill.()
    end
  end

  test "source text and list scrollbar layout return field diagnostics at the preparation boundary" do
    clear_font_cache()
    limits = Limits.effective()

    for {html, value, appearance, key} <- [
          {@text_field, "New", :source, :max_work},
          {@list_box, "Two", :fit, :max_entries}
        ] do
      assert {:ok, pdf} = HtmlToPdf.render(html, system_font_discovery: false)
      values = %{"x" => value}
      fill = fn -> Forms.fill(pdf, values, appearance: appearance) end
      assert {:ok, _} = fill.()

      assert {{:ok, _}, cost} =
               ResourceBudget.measure_operation(key, fn ->
                 {:ok, context} = Reader.read_context(pdf, nil)
                 {:ok, form} = FormValidator.inspect_document(context)

                 FormValidator.prepare_write(
                   context,
                   form,
                   values,
                   %{appearance: appearance},
                   :fill
                 )
               end)

      Limits.install(Map.put(limits, key, cost - 1))
      assert_fill_limit(fill, key, :layout)
      Limits.install(limits)
      assert {{:ok, filled}, total} = ResourceBudget.measure_operation(key, fill)
      Limits.install(Map.put(limits, key, total))
      assert {:ok, ^filled} = fill.()
      Limits.install(limits)
    end
  end

  defp clear_font_cache do
    :sys.replace_state(FontCache, fn state ->
      :ets.delete_all_objects(state.table)
      %{state | sizes: %{}}
    end)
  end

  defp assert_fill_limit(fill, limit, stage) do
    assert {:error, {:resource_limit_exceeded, diagnostic}} = fill.()
    assert diagnostic.reason == :resource_limit_exceeded and diagnostic.stage == stage
    assert diagnostic.module == Forms and diagnostic.operation == :fill
    assert diagnostic.source == "x" and diagnostic.message =~ Atom.to_string(limit)
  end

  test "fill and flatten each enforce the PDF byte limit on their revision" do
    assert {:ok, source} = HtmlToPdf.render(~s(<input type="checkbox" name="check">))
    values = %{"check" => true}
    assert {:ok, filled} = Forms.fill(source, values)
    assert {:ok, final} = Forms.flatten(filled, fields: ["check"])
    original = Limits.effective()

    Limits.install(%{original | max_input_bytes: byte_size(final)})
    assert {:ok, ^final} = Forms.fill(source, values, flatten: true)
    assert {:ok, []} = Forms.fields(final)

    for {cap, fill_succeeds?} <- [{byte_size(filled) - 1, false}, {byte_size(final) - 1, true}] do
      Limits.install(%{original | max_input_bytes: cap})
      assert match?({:ok, _}, Forms.fill(source, values)) == fill_succeeds?

      assert {:error, {:resource_limit_exceeded, %{operation: :fill, stage: :incremental_write}}} =
               Forms.fill(source, values, flatten: true)
    end

    Limits.install(%{original | max_work: 1})

    assert {:error, {:resource_limit_exceeded, %{operation: :fill}}} =
             Forms.fill(source, values, flatten: true)
  end

  test "password fill counts rendered mask bytes in aggregate appearance limits" do
    assert {:ok, pdf} = HtmlToPdf.render(~s(<input type="password" name="secret">))
    original = Limits.effective()
    Limits.install(Map.put(original, :max_output_bytes, 6))

    assert {:error, {:resource_limit_exceeded, diagnostic}} =
             Forms.fill(pdf, %{"secret" => "ABC"})

    assert diagnostic.stage == :forms and diagnostic.operation == :fill and
             diagnostic.source == "secret"

    assert diagnostic.message =~ "aggregate"

    assert {:ok, "••"} =
             NativeElixirPdfUtilities.Validators.FormValidator.password_display_text("AB")

    Limits.install(original)
    assert {:ok, _} = Forms.fill(pdf, %{"secret" => "AB"})
  end

  test "annotation contents and authors share the actual decoded UTF-8 allowance" do
    alias NativeElixirPdfUtilities.{Annotations, Info, Outlines}
    alias NativeElixirPdfUtilities.HtmlToPdf.PdfWriter

    assert {:ok, pdf} = PdfWriter.render([%{size: {100, 100}, boxes: []}])
    limits = Limits.effective()

    for text <- [String.duplicate("x", 64), "é✎"] do
      note = %{type: :text, rect: [10, 10, 25, 25], contents: text}
      assert {:ok, annotated} = Annotations.add(pdf, 1, note)
      assert {:ok, authored} = Annotations.add(pdf, 1, Map.put(note, :author, "A"))
      assert {:ok, titled} = Info.put(pdf, title: text)
      assert {:ok, bookmarked} = Outlines.put(pdf, [{text, 1}])

      Limits.install(%{limits | max_decoded_bytes: byte_size(text)})
      assert {:ok, %{title: ^text}} = Info.get(titled)
      assert {:ok, [%{title: ^text}]} = Outlines.get(bookmarked)
      assert {:ok, [%{contents: ^text}]} = Annotations.list(annotated)
      assert {:error, {:resource_limit_exceeded, diagnostic}} = Annotations.list(authored)
      assert diagnostic.operation == :list and diagnostic.module == Annotations
      assert diagnostic.message =~ "max_decoded_bytes"

      Limits.install(%{limits | max_decoded_bytes: byte_size(text) + 1})
      assert {:ok, [%{contents: ^text, author: "A"}]} = Annotations.list(authored)
      Limits.install(limits)
    end
  end

  test "a tagged edit accounts for the description retained in the structure tree" do
    alias NativeElixirPdfUtilities.Annotations

    assert {:ok, source} = HtmlToPdf.render("<p>Review</p>", tagged: true, lang: "en")
    note = %{type: :text, rect: [1, 1, 10, 10], contents: "Title"}
    assert {:ok, pdf} = Annotations.add(source, 1, note)
    assert {:ok, [%{reference: ref}]} = Annotations.list(pdf)

    Limits.install(%{Limits.effective() | max_decoded_bytes: byte_size(note.contents)})
    assert {:ok, [%{contents: "Title"}]} = Annotations.list(pdf)

    assert {:error, {:resource_limit_exceeded, diagnostic}} =
             Annotations.update(pdf, ref, %{contents: "Edit"})

    assert diagnostic.operation == :update and diagnostic.message =~ "max_decoded_bytes"
  end

  test "annotation geometry and generated appearance operands respect numeric token limits" do
    alias NativeElixirPdfUtilities.Annotations

    assert {:ok, blank} = HtmlToPdf.PdfWriter.render([%{size: {72, 72}, boxes: []}])
    limits = Limits.effective()
    Limits.install(%{limits | max_numeric_token_bytes: 12})
    rect = [0, 0, 1.0e-9, 12]
    stamp = %{type: :stamp, rect: rect, color: []}

    # The 12-byte width fits, but an even narrower rectangle or the derived
    # stroke and font size need longer decimal tokens.
    assert {:ok, pdf} = Annotations.add(blank, 1, stamp)
    assert {:ok, [%{reference: ref, rect: ^rect}]} = Annotations.list(pdf)

    for {operation, result} <- [
          {:add, Annotations.add(blank, 1, %{stamp | rect: [0, 0, 1.0e-10, 12]})},
          {:add, Annotations.add(blank, 1, %{stamp | color: [0]})},
          {:update, Annotations.update(pdf, ref, %{color: [0]})}
        ] do
      assert {:error, {:resource_limit_exceeded, diagnostic}} = result
      assert diagnostic.module == Annotations and diagnostic.operation == operation
      assert diagnostic.stage == :limits and diagnostic.message =~ "max_numeric_token_bytes"
    end

    Limits.install(limits)
    assert {:ok, updated} = Annotations.update(pdf, ref, %{color: [0]})
    assert {:ok, [%{color: [0], rect: ^rect}]} = Annotations.list(updated)
  end

  test "annotation updates propagate appearance reference limits" do
    alias NativeElixirPdfUtilities.Annotations
    alias NativeElixirPdfUtilities.HtmlToPdf.PdfWriter

    assert {:ok, pdf} = PdfWriter.render([%{size: {100, 100}, boxes: []}])
    assert {:ok, annotated} = Annotations.add(pdf, 1, %{type: :text, rect: [10, 10, 25, 25]})

    assert {:ok, [%{reference: {:ref, {id, generation}} = annotation}]} =
             Annotations.list(annotated)

    assert {:ok, context} = Reader.read_validated(annotated)
    assert {:ok, dictionary} = Reader.dictionary(context.document, annotation)
    next = context.document.trailer["Size"]
    final = dictionary["AP"]["N"]
    chain = Enum.map(next..(next + 14), &{&1, 0, {:value, {:ref, {&1 + 1, 0}}}})
    dictionary = Map.put(dictionary, "AP", %{"N" => {:ref, {next, 0}}})

    assert {:ok, updated} =
             IncrementalWriter.write(
               context,
               [{id, generation, {:value, dictionary}}, {next + 15, 0, {:value, final}} | chain]
             )

    Limits.install(%{Limits.effective() | max_depth: 10})

    assert {:error, {:resource_limit_exceeded, %{operation: :update}}} =
             Annotations.update(updated, annotation, %{contents: "Changed"})
  end

  test "editable combo text length is bounded independently of the input PDF" do
    path =
      NativeElixirPdfUtilities.TestSupport.Paths.fixture(
        "pdf_page_content/rotated-form-fields.pdf"
      )

    pdf = File.read!(path)
    Limits.install(%{Limits.effective() | max_input_bytes: 5_000})

    assert {:error, {:resource_limit_exceeded, %{source: "selection", message: message}}} =
             Forms.fill(pdf, %{"selection" => String.duplicate("x", 5_001)})

    assert message =~ "editable combo value"
  end

  test "password display limits propagate through fill and unsupported text flags stay rejected" do
    assert {:ok, pdf} = HtmlToPdf.render(~s(<input type="password" name="secret">))
    original = Limits.effective()
    Limits.install(Map.put(original, :max_output_bytes, 8))

    assert {:error, {:resource_limit_exceeded, diagnostic}} =
             Forms.fill(pdf, %{"secret" => "ABC"})

    assert diagnostic.stage == :forms and diagnostic.operation == :fill and
             diagnostic.source == "secret"

    assert diagnostic.message =~ "max_output_bytes"

    assert {:ok, "••"} =
             NativeElixirPdfUtilities.Validators.FormValidator.password_display_text("AB")

    Limits.install(original)
    assert {:ok, _} = Forms.fill(pdf, %{"secret" => "AB"})

    assert {:ok, context} = Reader.read_validated(pdf)

    assert {:ok, %{fields: [field]}} =
             NativeElixirPdfUtilities.Validators.FormValidator.inspect_document(context)

    {:ref, {id, generation}} = field.ref

    for flags <- [16_777_216, 33_554_432, 16_785_408, 33_562_624] do
      assert {:ok, unsupported} =
               IncrementalWriter.write(context, [
                 {id, generation, {:value, Map.put(field.dictionary, "Ff", flags)}}
               ])

      assert {:error, {:unsupported_form, diagnostic}} =
               Forms.fill(unsupported, %{"secret" => "AB"})

      assert diagnostic.stage == :forms and diagnostic.operation == :fill and
               diagnostic.source == "secret"

      assert diagnostic.message =~
               if(flags in [16_777_216, 16_785_408], do: "comb fields", else: "rich-text")
    end
  end
end
