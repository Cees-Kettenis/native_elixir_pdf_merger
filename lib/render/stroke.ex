defmodule NativeElixirPdfUtilities.Render.Stroke do
  @moduledoc false

  alias NativeElixirPdfUtilities.HtmlToPdf.PathGeometry
  alias NativeElixirPdfUtilities.Validators.{PdfValidator, ResourceBudgetValidator}

  @doc "PDF hairlines need a circular, one-pixel pen even under shear or unequal scaling."
  @spec project?(map()) :: boolean()
  def project?(graphics) do
    [a, b, c, d, _, _] = graphics.matrix
    graphics.width == 0 and (a * a + b * b != c * c + d * d or a * c + b * d != 0)
  end

  @doc "Serializes the shared PDF pen in the coordinate space of its path."
  @spec attributes(map(), number()) :: iodata()
  def attributes(state, scale) do
    width =
      if state.width == 0 do
        [a, b, _, _, _, _] = state.matrix
        pixels = :math.sqrt(a * a + b * b) * scale
        if pixels > 0, do: 1 / pixels, else: 0
      else
        state.width
      end

    dash =
      case state.dash do
        {[], _} ->
          ""

        {lengths, phase} ->
          PdfValidator.charge_reader_budget(:max_work, length(lengths))
          ~s( stroke-dasharray="#{coords(lengths)}" stroke-dashoffset="#{phase}")
      end

    [
      ~s( stroke="#{state.stroke}" stroke-opacity="#{state.stroke_opacity}" stroke-width="#{width}"),
      ~s( stroke-linecap="#{state.cap}" stroke-linejoin="#{state.join}" stroke-miterlimit="#{state.miter}"),
      dash
    ]
  end

  @doc "Positions absolute path coordinates without transforming the pen."
  @spec transform(list(), list()) :: list()
  def transform(segments, [a, b, c, d, e, f]) do
    PdfValidator.charge_reader_budget(:max_work, length(segments))

    Enum.map(segments, fn {op, values} ->
      {op,
       Enum.flat_map(Enum.chunk_every(values, 2), fn [x, y] ->
         [a * x + c * y + e, b * x + d * y + f]
       end)}
    end)
  end

  @doc false
  @spec path(list()) :: iodata()
  def path(segments) do
    Enum.map(segments, fn
      {"re", [x, y, w, h]} -> "M#{x} #{y}h#{w}v#{h}h#{-w}Z"
      {op, values} -> [op, coords(values)]
    end)
  end

  defp coords(values), do: Enum.map_join(values, " ", &to_string/1)

  @doc "Paints a hairline in page coordinates. The page's final scale is uniform."
  @spec projected(list(), map(), number(), iodata() | nil, iodata()) :: iodata()
  def projected(segments, graphics, scale, fill, edges) do
    PdfValidator.charge_reader_budget(:max_work, length(segments))

    segments =
      Enum.flat_map(segments, fn
        {"re", [x, y, w, h]} ->
          [{"M", [x, y]}, {"L", [x + w, y]}, {"L", [x + w, y + h]}, {"L", [x, y + h]}, {"Z", []}]

        segment ->
          [segment]
      end)

    pen = attributes(%{graphics | matrix: [1, 0, 0, 1, 0, 0], dash: {[], 0}}, scale)

    case graphics.dash do
      {[], _} ->
        [
          ~s(<path d="),
          path(transform(segments, graphics.matrix)),
          ~s("),
          edges,
          fill || ~s( fill="none"),
          pen,
          "/>"
        ]

      dash ->
        background =
          if fill do
            [~s(<path d="), path(transform(segments, graphics.matrix)), ~s("), edges, fill, "/>"]
          else
            []
          end

        painted = segments |> dashed(dash) |> transform(graphics.matrix)
        [background, ~s(<path d="), path(painted), ~s(" fill="none"), edges, pen, "/>"]
    end
  end

  # Dash distances are measured in user space before the CTM. Restart each
  # subpath at the given phase, keeping connections within a dash for joins.
  defp dashed(segments, {lengths, phase}) do
    PdfValidator.charge_reader_budget(:max_work, length(lengths))
    pattern = if rem(length(lengths), 2) == 1, do: lengths ++ lengths, else: lengths
    count = length(pattern)
    cycle = Enum.sum(pattern)
    initial = offset(pattern, :math.fmod(phase, cycle), true)

    segments
    |> Enum.map(fn {<<op>>, args} -> {op, args} end)
    |> PathGeometry.commands()
    |> Enum.chunk_while(
      [],
      fn
        {0, _} = move, [_ | _] = previous -> {:cont, Enum.reverse(previous), [move]}
        item, acc -> {:cont, [item | acc]}
      end,
      fn last -> {:cont, Enum.reverse(last), []} end
    )
    |> Enum.flat_map(fn commands ->
      {_, pieces} =
        commands
        |> PathGeometry.edges()
        |> Enum.reduce({initial, []}, fn {{x, y}, {u, v}}, acc ->
          dx = u - x
          dy = v - y
          distance = :math.sqrt(dx * dx + dy * dy)
          reserved = reserve_cycles(distance, cycle, count)
          split([x, y], [u, v], distance, pattern, reserved, acc)
        end)

      join_closed(commands, pieces)
    end)
  catch
    {:render_resource_limit, error} -> PdfValidator.abort_reader_budget(error)
  end

  # A dash crossing a closing edge has a join at the subpath origin, not
  # two exposed caps. Restore Z when one dash covers the complete contour.
  defp join_closed(commands, pieces) do
    ordered = Enum.reverse(pieces)

    with {4, []} <- List.last(commands),
         [{0, origin} | _] <- commands,
         [{"L", ^origin} | tail] <- pieces,
         [{"M", ^origin} | rest] <- ordered do
      case Enum.split_while(rest, fn {op, _} -> op == "L" end) do
        {_, []} -> Enum.reverse(tail, [{"Z", []}])
        {first, others} -> others ++ first
      end
    else
      _ -> ordered
    end
  end

  # Admit all full cycles before interpolating. A very short dash can be too
  # small to subtract from the edge length, or overflow floating division.
  defp reserve_cycles(distance, cycle, count) do
    if distance >= cycle do
      {n, d} = Float.ratio(distance)
      {p, q} = Float.ratio(cycle * 1.0)
      entries = div(n * q, d * p) * count

      case ResourceBudgetValidator.reserve(:max_entries, entries, :limits, module: __MODULE__) do
        :ok -> entries
        error -> PdfValidator.abort_reader_budget(error)
      end
    else
      0
    end
  end

  defp offset([length | rest], phase, on) do
    if phase > 0 and phase >= length and rest != [],
      do: offset(rest, phase - length, not on),
      else: {max(length - phase, 0), rest, on, true}
  end

  defp split(
         [x, y] = from,
         [u, v] = to,
         distance,
         pattern,
         reserved,
         {{remain, rest, on, start}, pieces}
       ) do
    if reserved <= 0, do: PdfValidator.charge_reader_budget(:max_entries, 1)

    stop =
      if distance <= remain,
        do: to,
        else: [x + (u - x) * remain / distance, y + (v - y) * remain / distance]

    pieces = if on and start, do: [{"M", from} | pieces], else: pieces
    pieces = if on, do: [{"L", stop} | pieces], else: pieces

    if distance < remain do
      {{remain - distance, rest, on, false}, pieces}
    else
      [next | tail] = if rest == [], do: pattern, else: rest
      acc = {{next, tail, not on, true}, pieces}

      if distance == remain,
        do: acc,
        else: split(stop, to, distance - remain, pattern, reserved - 1, acc)
    end
  end
end
