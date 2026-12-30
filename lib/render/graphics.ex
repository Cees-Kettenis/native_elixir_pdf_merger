defmodule NativeElixirPdfUtilities.Render.Graphics do
  @moduledoc false

  alias NativeElixirPdfUtilities.Diagnostics
  alias NativeElixirPdfUtilities.Render.Stroke

  alias NativeElixirPdfUtilities.Validators.{
    PdfGraphicsValidator,
    PdfValidator,
    RenderGraphicsValidator,
    RenderWorkValidator
  }

  @doc false
  @spec new() :: map()
  def new do
    %{
      matrix: [1, 0, 0, 1, 0, 0],
      fill: "#000000",
      fill_components: 1,
      stroke: "#000000",
      stroke_components: 1,
      fill_opacity: 1,
      stroke_opacity: 1,
      blend: "normal",
      width: 1,
      cap: "butt",
      join: "miter",
      miter: 10,
      dash: {[], 0}
    }
  end

  # Unlike the graphics state, the current path is not saved or restored by q/Q.
  @doc false
  @spec path() :: map()
  def path,
    do: %{segments: [], current: nil, start: nil, clip: nil, rectangles: true, rectangle: nil}

  @doc false
  @spec execute(map(), map(), map(), map()) ::
          {:ok, map(), map(), iodata() | {:rectangle, tuple(), iodata()} | {:projected, iodata()},
           iodata() | nil}
          | {:error, Diagnostics.detailed_error()}
  def execute(instruction, graphics, path, context) do
    with {:ok, action} <- RenderGraphicsValidator.prepare(instruction, graphics, path, context) do
      case action do
        {:state, updated} ->
          {:ok, updated, path, [], nil}

        {:color, fill?, components, values} ->
          state =
            if fill?,
              do: %{graphics | fill: color(values), fill_components: components},
              else: %{graphics | stroke: color(values), stroke_components: components}

          {:ok, state, path, [], nil}

        {:segment, op, args} ->
          {:ok, graphics, segment(path, op, args), [], nil}

        {:clip, rule} ->
          {:ok, graphics, %{path | clip: rule}, [], nil}

        {:paint, op} ->
          close = if op in ~w(s b b*), do: [{"Z", []}], else: []
          segments = Enum.reverse(path.segments, close)
          data = Stroke.path(segments)

          svg =
            if op != "n" and path.segments != [] do
              case op do
                fill when fill in ~w(f F f*) ->
                  paint(
                    aligned(path, graphics, context, data, :fill),
                    op,
                    graphics,
                    context,
                    path.rectangles
                  )

                "S" ->
                  stroke(path, graphics, context, data, segments)

                _ ->
                  stroke_path(segments, data, op, graphics, context, path.rectangles)
              end
            else
              []
            end

          # W/W* clip subsequent operations only, after the current path is painted.
          clip =
            if path.clip do
              data = aligned(path, graphics, context, data, :clip)
              [~s(<path clip-rule="#{path.clip}" d="), data, ~s("/>)]
            end

          {:ok, graphics, path(), svg, clip}
      end
    end
  end

  # A single solid horizontal or vertical stroke with butt caps is a
  # rectangular rule. Align thin rules just as we do filled table borders.
  defp stroke(path, state, context, data, segments) do
    with %{segments: [{"L", _}, {"M", _}], start: [x, y], current: [u, v]} <- path,
         %{cap: "butt", dash: {[], _}} <- state,
         device when is_list(device) <- context[:device],
         [sx, b, c, sy, tx, ty] when b == 0 and c == 0 <-
           PdfValidator.multiply_matrices(device, state.matrix),
         true <- (x == u and y != v) or (y == v and x != u),
         {origin, scale, offset} = if(x == u, do: {x, sx, tx}, else: {y, sy, ty}),
         true <- abs(scale) >= 1.0e-12 and abs(scale) * state.width <= 1 do
      width = if state.width == 0, do: 1 / abs(scale), else: state.width
      {pixel, count} = interval(origin - width / 2, width, scale, offset, :fill)
      {edge, span} = {(pixel - offset) / scale, count / scale}
      {left, top, w, h} = if x == u, do: {edge, y, span, v - y}, else: {x, edge, u - x, span}
      box = {min(left, left + w), min(top, top + h), max(left, left + w), max(top, top + h)}

      RenderWorkValidator.paint(
        context.target,
        RenderWorkValidator.project(box, [sx, b, c, sy, tx, ty])
      )

      rectangle = "M#{left} #{top}h#{w}v#{h}h#{-w}Z"
      fill = %{state | fill: state.stroke, fill_opacity: state.stroke_opacity}
      paint(rectangle, "f", fill, context, true)
    else
      _ -> stroke_path(segments, data, "S", state, context, path.rectangles)
    end
  end

  defp stroke_path(segments, data, op, state, context, rectangles?) do
    reserve_path(context, state, segments, if(op in ~w(S s), do: 1, else: 2))

    if Stroke.project?(state) do
      {fill, edges} = style(op, state, rectangles?)
      {:projected, Stroke.projected(segments, state, context.scale, fill, edges)}
    else
      paint(data, op, state, context, rectangles?)
    end
  end

  # Clip rectangles cover every touched pixel. Adjacent fills share the
  # nearest edge, with a one-pixel minimum so fine table rules stay visible.
  defp aligned(path, graphics, context, data, mode) do
    device =
      path.rectangle && context[:device] &&
        PdfValidator.multiply_matrices(context.device, graphics.matrix)

    case {path.rectangle, device} do
      {[x, y, w, h], [sx, b, c, sy, tx, ty]}
      when b == 0 and c == 0 and abs(sx) >= 1.0e-12 and abs(sy) >= 1.0e-12 and w != 0 and h != 0 ->
        {left, width} = interval(x, w, sx, tx, mode)
        {top, height} = interval(y, h, sy, ty, mode)

        if mode == :fill do
          RenderWorkValidator.paint(context.target, {left, top, left + width, top + height})
        end

        {x, w} = {(left - tx) / sx, width / sx}
        {y, h} = {(top - ty) / sy, height / sy}
        data = "M#{x} #{y}h#{w}v#{h}h#{-w}Z"

        if mode == :fill and context[:direct] == true and graphics.blend == "normal" and
             graphics.fill_opacity == 1 do
          rect = {:rect, left, top, width, height}
          "#" <> hex = graphics.fill
          <<r, g, b>> = Base.decode16!(hex)
          {:rectangle, {:fill, [rect], {r, g, b, 255}, :nonzero}, data}
        else
          data
        end

      _ ->
        if mode == :fill, do: reserve_path(context, graphics, path.segments, 0)
        data
    end
  end

  defp reserve_path(context, graphics, segments, mode) do
    if context[:target] do
      matrix = PdfValidator.multiply_matrices(context.device, graphics.matrix)
      bounds = RenderWorkValidator.bounds(segments)
      RenderWorkValidator.path(context.target, bounds, matrix, graphics, mode)
    end
  end

  defp interval(origin, size, scale, offset, mode) do
    a = origin * scale + offset
    b = a + size * scale

    {left, right} =
      if mode == :clip do
        {floor(min(a, b)), ceil(max(a, b))}
      else
        left = floor(min(a, b) + 0.5)
        {left, max(left + 1, floor(max(a, b) + 0.5))}
      end

    {left, right - left}
  end

  defp segment(path, op, args) do
    {data, current, start} =
      case {op, args} do
        {"m", point} ->
          {{"M", point}, point, point}

        {"l", point} ->
          {{"L", point}, point, path.start}

        {"re", [x, y, _, _]} ->
          {{"re", args}, [x, y], [x, y]}

        {"h", []} ->
          {{"Z", []}, path.start, path.start}

        {"c", [_, _, _, _, x, y]} ->
          {{"C", args}, [x, y], path.start}

        {"v", [_, _, x, y]} ->
          {{"C", path.current ++ args}, [x, y], path.start}

        {"y", [_, _, x, y]} ->
          {{"C", args ++ [x, y]}, [x, y], path.start}
      end

    %{
      path
      | segments: [data | path.segments],
        current: current,
        start: start,
        rectangle: if(op == "re" and path.segments == [], do: args),
        rectangles: path.rectangles and op == "re"
    }
  end

  defp style(op, state, rectangles?) do
    [a, b, c, d, _, _] = state.matrix

    # Keep adjacent, axis-aligned fills from showing seams at fractional pixels.
    edges =
      if rectangles? and ((b == 0 and c == 0) or (a == 0 and d == 0)),
        do: ~s( shape-rendering="crispEdges"),
        else: ""

    fill =
      if op in ~w(f F f* B B* b b*) do
        rule = if op in ~w(f* B* b*), do: "evenodd", else: "nonzero"
        ~s( fill="#{state.fill}" fill-opacity="#{state.fill_opacity}" fill-rule="#{rule}")
      end

    {fill, edges}
  end

  defp paint(data, op, state, context, rectangles?) do
    {fill, edges} = style(op, state, rectangles?)
    fill = fill || ~s( fill="none")
    stroke = if op in ~w(S s B B* b b*), do: Stroke.attributes(state, context.scale), else: []

    case data do
      {:rectangle, command, path} ->
        {:rectangle, command, [~s(<path d="), path, ~s("), edges, fill, stroke, "/>"]}

      _ ->
        [~s(<path d="), data, ~s("), edges, fill, stroke, "/>"]
    end
  end

  @doc false
  @spec color([number()]) :: String.t()
  def color(values) do
    channels =
      case PdfGraphicsValidator.clamp_color(values) do
        [gray] -> [gray, gray, gray]
        [_, _, _] = rgb -> rgb
        [c, m, y, k] -> for ink <- [c, m, y], do: (1 - ink) * (1 - k)
      end

    bytes = for channel <- channels, into: <<>>, do: <<round(channel * 255)>>
    "#" <> Base.encode16(bytes)
  end
end
