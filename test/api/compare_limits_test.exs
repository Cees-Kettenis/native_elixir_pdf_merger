defmodule NativeElixirPdfUtilities.CompareLimitsTest do
  use ExUnit.Case, async: false

  alias NativeElixirPdfUtilities.{Compare, HtmlToPdf, Limits}
  alias NativeElixirPdfUtilities.TestSupport.ResourceBudget

  test "text edits share the operation work allowance and stop at its boundary" do
    limits = Limits.effective()
    on_exit(fn -> Limits.install(limits) end)
    assert {:ok, original} = HtmlToPdf.render(String.duplicate("a ", 63) <> "b")
    assert {:ok, revised} = HtmlToPdf.render(String.duplicate("b ", 63) <> "a")
    assert {:ok, small} = HtmlToPdf.render(String.duplicate("a ", 62) <> "b b")
    compare = fn pdf -> Compare.compare(original, pdf, mode: :content) end

    assert {{:ok, %{changed?: true} = report}, work} =
             ResourceBudget.measure_operation(:max_work, fn -> compare.(revised) end)

    Limits.install(%{limits | max_work: work})
    assert {:ok, ^report} = compare.(revised)
    Limits.install(%{limits | max_work: work - 1})
    assert {:ok, %{changed?: true}} = compare.(small)
    assert {:error, {:resource_limit_exceeded, diagnostic}} = compare.(revised)
    assert diagnostic.stage == :limits and diagnostic.reason == :resource_limit_exceeded
    assert diagnostic.operation == :compare and diagnostic.module == Compare
    assert diagnostic.message =~ "max_work"
  end

  test "review labels stop at a failed width instead of treating it as text to truncate" do
    alias NativeElixirPdfUtilities.HtmlToPdf.Font

    limits = Limits.effective()
    on_exit(fn -> Limits.install(limits) end)
    assert {:ok, pdf} = HtmlToPdf.render("Identical")
    assert {:ok, _} = Compare.visual(pdf, pdf)

    # Stop one unit before the first review heading has been measured.
    {width, work} =
      ResourceBudget.measure_operation(:max_work, fn ->
        {:ok, _} = Compare.compare(pdf, pdf)
        {:ok, registry} = Font.load_registry(system_font_discovery: false)
        {:ok, _, font} = Font.resolve("DejaVu Sans", 400, :normal, registry)
        Font.text_width("Side by side", font, 15)
      end)

    assert is_number(width)
    Limits.install(%{limits | max_work: work - 1})

    for {operation, run} <- [
          {:visual, fn -> Compare.visual(pdf, pdf) end},
          {:compare, fn -> Compare.compare(pdf, pdf, include_pdf: true) end}
        ] do
      assert {:error, {:resource_limit_exceeded, diagnostic}} = run.()
      assert diagnostic.stage == :layout and diagnostic.reason == :resource_limit_exceeded
      assert diagnostic.operation == operation and diagnostic.module == Compare
      assert diagnostic.message =~ "max_work"
    end
  end

  @tag :tmp_dir
  test "both documents share one input allowance, even if byte identical", %{tmp_dir: dir} do
    assert {:ok, pdf} = HtmlToPdf.render("Shared budget")
    path = Path.join(dir, "input.pdf")
    File.write!(path, pdf)
    limits = Limits.effective()
    on_exit(fn -> Limits.install(limits) end)
    bytes = byte_size(pdf) * 2
    Limits.install(%{limits | max_input_bytes: bytes})
    assert {:ok, %{changed?: false}} = Compare.compare_files(path, path)
    Limits.install(%{limits | max_input_bytes: bytes - 1})

    assert {:error, {:resource_limit_exceeded, %{source: "revised", operation: :compare}}} =
             Compare.compare(pdf, pdf)

    assert {:error, {:resource_limit_exceeded, %{source: ^path, stage: :file}}} =
             Compare.compare_files(path, path)
  end
end
