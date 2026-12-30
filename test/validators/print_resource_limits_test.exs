defmodule NativeElixirPdfUtilities.Validators.PrintResourceLimitsTest do
  use ExUnit.Case, async: false

  alias NativeElixirPdfUtilities.{HtmlToPdf, Limits}
  alias NativeElixirPdfUtilities.HtmlToPdf.PdfWriter

  alias NativeElixirPdfUtilities.Validators.{
    HtmlValidator,
    PrintMediaValidator,
    ResourceBudgetValidator,
    WriterValidator
  }

  test "print options apply the numeric ceiling to each viewport axis and density" do
    maximum = Limits.get(:max_numeric_magnitude)

    for options <- [
          &[print_viewport: {&1, 100}],
          &[print_viewport: {100, &1}],
          &[image_selection_density: &1]
        ] do
      for value <- [1, maximum] do
        opts = options.(value)
        assert :ok = PrintMediaValidator.validate_options(opts)
        assert {:ok, %{type: :print}} = PrintMediaValidator.context(opts)
        assert {:ok, %{type: :print}} = PrintMediaValidator.renderer_context(opts)
        assert {:ok, %{width: 4.0}} = PrintMediaValidator.client_context(opts, {3, 3})
      end

      for {value, reason, detail} <- [
            {maximum + 1, :resource_limit_exceeded, "max_numeric_magnitude"},
            {0, :invalid_options, "positive"},
            {-1, :invalid_options, "positive"}
          ] do
        opts = options.(value)

        assert {:error, {^reason, %{stage: :options, reason: ^reason, message: message}}} =
                 failure =
                 PrintMediaValidator.validate_options(opts)

        assert message =~ detail
        assert PrintMediaValidator.context(opts) == failure
        assert PrintMediaValidator.renderer_context(opts) == failure
        assert PrintMediaValidator.client_context(opts, {3, 3}) == failure

        assert {:error, {^reason, %{stage: :options, operation: :render}}} =
                 HtmlToPdf.render("", opts)
      end
    end

    assert {:ok, "%PDF-" <> _} = HtmlToPdf.render("", print_viewport: {maximum, 100})
  end

  test "nested print checks return their errors without interrupting the render or resetting counters" do
    maximum = Limits.get(:max_numeric_magnitude)
    opts = [image_selection_density: maximum + 1]

    assert :ok =
             HtmlValidator.with_render_budget(fn ->
               HtmlValidator.reserve_render_resource(:max_work, 7, :layout)

               assert {:error, {:resource_limit_exceeded, %{stage: :options}}} =
                        PrintMediaValidator.context(opts)

               for viewport <- [{maximum + 1, 0}, {0, maximum + 1}] do
                 assert {:error, {:resource_limit_exceeded, %{stage: :layout}}} =
                          PrintMediaValidator.client_context([], viewport)
               end

               assert {:ok, %{height: +0.0}} =
                        PrintMediaValidator.client_context([], {maximum, 0})

               assert ResourceBudgetValidator.snapshot() == %{max_work: 7}
               :ok
             end)
  end

  test "writer size validation and serialization respect both byte ceilings and recover" do
    limits = Limits.effective()
    on_exit(fn -> Limits.install(limits) end)
    pages = [%{size: {100, 100}, boxes: []}]
    assert {:ok, pdf} = PdfWriter.render(pages)
    size = byte_size(pdf)

    assert :ok = WriterValidator.check_output_size(0)

    assert {:error, {:invalid_pdf_input, %{stage: :writer}}} =
             WriterValidator.check_output_size(-1)

    for key <- [:max_input_bytes, :max_output_bytes] do
      Limits.install(Map.put(limits, key, size - 1))
      assert :ok = WriterValidator.check_output_size(size - 1)

      assert {:error,
              {:resource_limit_exceeded,
               %{stage: :writer, module: WriterValidator, message: message}}} =
               WriterValidator.check_output_size(size)

      assert message =~ Atom.to_string(key)
      assert message =~ to_string(size - 1)

      assert {:error, {:resource_limit_exceeded, %{operation: :write_pdf, message: ^message}}} =
               PdfWriter.render(pages)

      Limits.install(Map.put(limits, key, 1))

      assert :ok =
               HtmlValidator.with_render_budget(fn ->
                 assert {:error, {:resource_limit_exceeded, %{stage: :writer}}} =
                          WriterValidator.check_output_size(size)

                 assert {:error,
                         {:resource_limit_exceeded, %{operation: :write_pdf, stage: :writer}}} =
                          PdfWriter.render(pages)

                 :ok
               end)

      Limits.install(Map.put(limits, key, size))
      assert {:ok, ^pdf} = PdfWriter.render(pages)
    end

    Limits.install(%{limits | max_output_bytes: 1})

    assert {:error, {:resource_limit_exceeded, %{operation: :render, stage: :writer}}} =
             HtmlToPdf.render("")

    Limits.install(limits)
    assert {:ok, "%PDF-" <> _} = HtmlToPdf.render("")
  end
end
