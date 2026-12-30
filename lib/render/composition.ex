defmodule NativeElixirPdfUtilities.Render.Composition do
  @moduledoc false

  alias NativeElixirPdfUtilities.Validators.{PdfValidator, RenderContentValidator}

  @doc "Keeps a clip in page coordinates until the enclosed paint modes are known."
  @spec clip(iodata(), list(), list(), {String.t(), number()} | nil) :: tuple()
  def clip(path, matrix, items, group \\ nil), do: {:clip, path, matrix, items, group}

  @doc "Composites each page independently of its output background."
  @spec render(list(), map()) :: {:ok, iodata()} | {:error, term()}
  def render(items, context) do
    {layers, {depth, definitions}} = layers(items, context.pixels, [])
    # A sheet or fractional tile already has an isolating clip in Canvas.
    isolate = context.layers == 0 and Enum.any?(layers, &match?({:blend, _, _}, &1))

    with :ok <-
           RenderContentValidator.layer(
             %{context | layers: context.layers + depth},
             if(isolate, do: 1, else: 0)
           ) do
      drawing = composite(layers)

      if isolate,
        do: {:ok, [definitions, ~s(<g style="isolation:isolate">), drawing, "</g>"]},
        else: {:ok, [definitions, drawing]}
    end
  end

  # Resvg composites a clipped SVG group onto a transparent surface. PDF
  # clips only restrict coverage. Lift each blend outside all its clips,
  # stopping at the nearest isolated transparency group.
  defp layers(items, pixels, definitions) do
    Enum.flat_map_reduce(items, {0, definitions}, fn
      {:clip, path, matrix, body, group}, {peak, defs} ->
        {children, {depth, defs}} = layers(body, pixels, defs)
        id = "clip#{System.unique_integer([:positive])}"

        definition = [
          ~s|<clipPath id="#{id}" transform="matrix(#{Enum.join(matrix, " ")})">|,
          path,
          "</clipPath>"
        ]

        defs = [definition | defs]
        attr = ~s|clip-path="url(##{id})"|

        case group do
          nil ->
            runs = clipped(children, attr)
            extra = max(0, length(runs) - 1)
            PdfValidator.charge_reader_budget(:max_raster_work, extra * pixels)
            PdfValidator.charge_reader_budget(:max_work, extra * IO.iodata_length(definition))
            {runs, {max(peak, depth + 1), defs}}

          {mode, opacity} ->
            # The invocation's opacity and blend apply to the composite once.
            drawing = [
              ~s|<g #{attr} opacity="#{opacity}" style="isolation:isolate">|,
              composite(children),
              "</g>"
            ]

            if mode == "normal" do
              {[drawing], {max(peak, depth + 1), defs}}
            else
              PdfValidator.charge_reader_budget(:max_raster_work, pixels)
              {[{:blend, mode, drawing}], {max(peak, depth + 2), defs}}
            end
        end

      {:blend, _, _} = paint, {peak, defs} ->
        PdfValidator.charge_reader_budget(:max_raster_work, pixels)
        {[paint], {max(peak, 1), defs}}

      drawing, acc ->
        {[drawing], acc}
    end)
  end

  defp clipped(children, attr) do
    open = ~s|<g #{attr}>|

    children
    |> Enum.chunk_by(&match?({:blend, _, _}, &1))
    |> Enum.flat_map(fn
      [{:blend, _, _} | _] = paints ->
        for {:blend, mode, paint} <- paints, do: {:blend, mode, [open, paint, "</g>"]}

      normal ->
        [[open, normal, "</g>"]]
    end)
  end

  defp composite(layers) do
    Enum.map(layers, fn
      {:blend, mode, drawing} -> [~s|<g style="mix-blend-mode:#{mode}">|, drawing, "</g>"]
      normal -> normal
    end)
  end
end
