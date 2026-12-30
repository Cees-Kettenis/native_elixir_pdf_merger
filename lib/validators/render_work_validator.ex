defmodule NativeElixirPdfUtilities.Validators.RenderWorkValidator do
  @moduledoc false

  alias NativeElixirPdfUtilities.Diagnostics
  alias NativeElixirPdfUtilities.Validators.PdfValidator

  @type target :: {pos_integer(), pos_integer(), reference() | nil}
  @type bounds :: {number(), number(), number(), number()}

  @doc "Accounts for a clipped tile's intermediate layer separately from the output canvas."
  @spec with_tile(map(), boolean(), (target() -> result)) ::
          result | {:error, Diagnostics.detailed_error()}
        when result: term()
  def with_tile(layout, clip?, draw) do
    if clip? do
      key = make_ref()
      target = {layout.width, layout.height, key}

      try do
        result = draw.(target)

        # Resvg 0.51 isolates the group, pads its bounds by two pixels on
        # each edge and only applies the clip after rendering its children.
        case {result, Process.get(key)} do
          {{:ok, _}, {l, t, r, b}} -> charge(target, {l - 2, t - 2, r + 2, b + 2})
          _ -> :ok
        end

        result
      after
        Process.delete(key)
      end
    else
      draw.({layout.width, layout.height, nil})
    end
  rescue
    ArithmeticError ->
      Diagnostics.error(
        :geometry,
        :invalid_pdf_input,
        "preview drawing exceeds the numeric range"
      )
  end

  @doc "Bounds a canonical path by its endpoints and curve control points."
  @spec bounds(list()) :: bounds()
  def bounds(segments) do
    Enum.reduce(segments, nil, fn
      {"re", [x, y, w, h]}, box ->
        union(box, {min(x, x + w), min(y, y + h), max(x, x + w), max(y, y + h)})

      {_, coordinates}, box ->
        points(coordinates, box)
    end)
  end

  defp points(coordinates, box) do
    case coordinates do
      [] -> box
      [x, y | rest] -> points(rest, union(box, {x, y, x, y}))
    end
  end

  defp union(first, {x, y, u, v} = next) do
    case first do
      nil -> next
      {l, t, r, b} -> {min(l, x), min(t, y), max(r, u), max(b, v)}
    end
  end

  @doc "Projects an axis-aligned bounding box through the drawing and device transforms."
  @spec project(bounds(), list()) :: bounds()
  def project({x, y, u, v}, [a, b, c, d, e, f]) do
    {min(a * x, a * u) + min(c * y, c * v) + e, min(b * x, b * u) + min(d * y, d * v) + f,
     max(a * x, a * u) + max(c * y, c * v) + e, max(b * x, b * u) + max(d * y, d * v) + f}
  end

  @doc "Charges fill and stroke passes separately. The pen is transformed in user space."
  @spec path(target(), bounds(), list(), map(), 0 | 1 | 2) :: :ok
  def path(target, bounds, matrix, graphics, mode) do
    {l, t, r, b} = box = project(bounds, matrix)
    if mode != 1, do: paint(target, box)

    if mode != 0 do
      [a, skew_y, skew_x, d, _, _] = matrix
      join = if graphics.join == "miter", do: graphics.miter, else: 1
      # Square caps can reach the diagonal of the pen at a rotated endpoint.
      reach = if graphics.cap == "square", do: max(join, :math.sqrt(2)), else: max(join, 1)
      radius = graphics.width / 2 * reach
      dx = if graphics.width == 0, do: reach / 2, else: radius * (abs(a) + abs(skew_x))
      dy = if graphics.width == 0, do: reach / 2, else: radius * (abs(skew_y) + abs(d))
      paint(target, {l - dx, t - dy, r + dx, b + dy})
    end

    :ok
  end

  @doc "Reserves each paint before dispatch, including placements of cached masks."
  @spec paint(target(), bounds()) :: :ok
  def paint({_, _, key} = target, box) do
    if key, do: Process.put(key, union(Process.get(key), box))
    charge(target, box)
  end

  defp charge({width, height, _}, {l, t, r, b}) do
    w = max(0, min(width, ceil(r)) - max(0, floor(l)))
    h = max(0, min(height, ceil(b)) - max(0, floor(t)))
    PdfValidator.charge_reader_budget(:max_raster_work, w * h)
  end
end
