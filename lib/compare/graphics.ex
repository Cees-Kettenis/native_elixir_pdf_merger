defmodule NativeElixirPdfUtilities.Compare.Graphics do
  @moduledoc false

  alias NativeElixirPdfUtilities.Validators.PdfValidator

  @doc false
  @spec changes([map()], [map()], [map()], map()) :: [map()]
  def changes(original_pages, revised_pages, pairs, opts) do
    originals = Map.new(original_pages, &{&1.number, &1})
    revisions = Map.new(revised_pages, &{&1.number, &1})

    pairs
    |> Enum.filter(&(&1.original != nil and &1.revised != nil))
    |> Enum.flat_map(fn pair ->
      original = Map.fetch!(originals, pair.original)
      revised = Map.fetch!(revisions, pair.revised)

      {images, matched_images} =
        if opts.compare_images,
          do: compare(original.images, revised.images, pair, :image, opts),
          else: {[], []}

      if opts.compare_layout do
        {vectors, matched_vectors} =
          compare(original.vectors, revised.vectors, pair, :vector, opts)

        matches =
          Enum.filter(matched_images ++ matched_vectors, fn {a, b} ->
            is_integer(a[:paint_index]) and is_integer(b[:paint_index])
          end)

        text =
          if matches == [] and original[:tokens] == revised[:tokens],
            do: [],
            else: matched_text(original, revised, opts.position_tolerance)

        images ++ vectors ++ paint_order(matches ++ text, pair)
      else
        images
      end
    end)
  end

  defp compare(original, revised, pair, subject, opts) do
    if original == revised do
      {[], Enum.zip(original, revised)}
    else
      # Reserve unchanged occurrences before pairing moves. A repeated logo that
      # disappears in one location must not displace copies elsewhere on the page.
      tolerance = opts.position_tolerance
      {unchanged, before, after_items} = same_placements(original, revised, tolerance)

      {moves, before, after_items} =
        pair_items(before, after_items, & &1.key, &(&1.key == &2.key))

      {replacements, removed, added} =
        pair_items(
          Enum.sort_by(before, & &1.rect),
          Enum.sort_by(after_items, & &1.rect),
          & &1.rect,
          fn a, b -> placement(a.rect, b.rect, tolerance) == :unchanged end
        )

      shifts =
        for {a, b} <- moves,
            opts.compare_layout,
            action = placement(a.rect, b.rect, tolerance),
            action != :unchanged do
          change(pair, subject, action, a, b)
        end

      changes =
        shifts ++
          Enum.map(replacements, fn {a, b} -> change(pair, subject, :modified, a, b) end) ++
          Enum.map(removed, &change(pair, subject, :removed, &1, nil)) ++
          Enum.map(added, &change(pair, subject, :added, nil, &1))

      {changes, unchanged}
    end
  end

  defp same_placements(original, revised, tolerance) do
    by_content = &{&1.key, &1.rect}
    left = Enum.sort_by(original, by_content)
    right = Enum.sort_by(revised, by_content)

    pair_items(left, right, by_content, fn a, b ->
      a.key == b.key and placement(a.rect, b.rect, tolerance) == :unchanged
    end)
  end

  defp matched_text(original, revised, tolerance) do
    # Colour and other paint properties distinguish superimposed copies of
    # the same word. Match those copies before checking their order.
    painted = fn page ->
      for token <- Map.get(page, :tokens, []),
          is_integer(token.paint_index) or Map.has_key?(token, :paint_parts),
          do: %{token | key: {token.key, token.style}}
    end

    left = painted.(original)
    right = painted.(revised)

    matches =
      if left == right do
        Enum.zip(left, right)
      else
        {matches, _, _} = same_placements(left, right, tolerance)
        matches
      end

    Enum.flat_map(matches, fn {a, b} = match ->
      if Map.has_key?(a, :paint_parts) or Map.has_key?(b, :paint_parts) do
        match_parts(parts(a, b), parts(b, a), 0, [])
      else
        [match]
      end
    end)
  end

  defp parts(token, other) do
    parts = Map.get(token, :paint_parts, [token])

    if token.text == other.text do
      parts
    else
      # Equal comparison keys can have different original byte lengths.
      # Decompose before measuring so an accent can span two operands.
      Enum.map(parts, fn part ->
        %{part | text: part.text |> String.downcase() |> String.normalize(:nfd)}
      end)
    end
  end

  # Walk both operand boundaries once. One Tj can correspond to multiple
  # pieces on the other side. A shared index cannot invert against itself.
  defp match_parts(left, right, offset, acc) do
    case {left, right} do
      {[a | rest_a], [b | rest_b]} ->
        PdfValidator.charge_reader_budget(:max_work, 1)
        delta = offset + byte_size(a.text) - byte_size(b.text)

        acc =
          if is_integer(a.paint_index) and is_integer(b.paint_index) do
            # If "1|00" becomes "10|0", only the middle digit is shared
            # between the original "00" and the revised "10".
            [l, t, r, d] = a.rect
            [x, y, u, v] = b.rect
            ink = [max(l, x), max(t, y), min(r, u), min(d, v)]
            [{%{paint_index: a.paint_index, rect: ink}, b} | acc]
          else
            acc
          end

        cond do
          delta < 0 -> match_parts(rest_a, right, offset + byte_size(a.text), acc)
          delta > 0 -> match_parts(left, rest_b, offset - byte_size(b.text), acc)
          true -> match_parts(rest_a, rest_b, 0, acc)
        end

      _ ->
        acc
    end
  end

  # Reordering disjoint drawings has no effect. Only inspect pairs whose
  # relative paint order changed, stopping at the first overlapping region.
  @doc false
  @spec paint_order([{map(), map()}], map()) :: [map()]
  def paint_order(matches, pair) do
    if Enum.all?(matches, fn {a, b} -> a.paint_index == b.paint_index end) do
      []
    else
      matches
      |> Enum.sort_by(fn {a, b} -> {a.paint_index, b.paint_index} end)
      |> Enum.reduce_while(:gb_sets.empty(), fn {a, b}, seen ->
        later = :gb_sets.iterator_from({b.paint_index + 1, nil}, seen)

        ink = {Map.get(a, :ink_rect, a.rect), Map.get(a, :cap_radius, 0)}

        case overlap(later, ink) do
          nil ->
            entry = {b.paint_index, ink}
            {:cont, :gb_sets.add(entry, seen)}

          rect ->
            {:halt,
             [
               %{
                 type: :layout,
                 action: :modified,
                 subject: :paint_order,
                 original: %{page: pair.original, rect: rect},
                 revised: %{page: pair.revised, rect: rect}
               }
             ]}
        end
      end)
      |> case do
        [change] -> [change]
        _ -> []
      end
    end
  end

  defp overlap(iterator, {[left, top, right, bottom], radius} = ink) do
    case :gb_sets.next(iterator) do
      :none ->
        nil

      {{_, {[x, y, u, v], other}}, rest} ->
        PdfValidator.charge_reader_budget(:max_work, 4)

        # Two capsule bounds may touch at their corners without the round
        # ends meeting. Measure the gap between the unexpanded centerlines.
        sum = radius + other
        dx = max(0, max(x - right, left - u) + sum)
        dy = max(0, max(y - bottom, top - v) + sum)

        l = max(left, x)
        t = max(top, y)
        r = min(right, u)
        b = min(bottom, v)

        if l < r and t < b and
             (sum == 0 or dx * dx + dy * dy < sum * sum),
           do: [l, t, r, b],
           else: overlap(rest, ink)
    end
  end

  # Merge the sorted occurrence lists once per matching rule, even on pages
  # with thousands of identical paths or repeated image resources.
  defp pair_items(left, right, order, match?, matched \\ [], removed \\ [], added \\ []) do
    case {left, right} do
      {[a | rest_a], [b | rest_b]} ->
        cond do
          match?.(a, b) ->
            pair_items(rest_a, rest_b, order, match?, [{a, b} | matched], removed, added)

          order.(a) < order.(b) ->
            pair_items(rest_a, right, order, match?, matched, [a | removed], added)

          true ->
            pair_items(left, rest_b, order, match?, matched, removed, [b | added])
        end

      _ ->
        {Enum.reverse(matched), Enum.reverse(removed, left), Enum.reverse(added, right)}
    end
  end

  defp placement([x, y, right, bottom], [u, v, new_right, new_bottom], tolerance) do
    cond do
      abs(right - x - (new_right - u)) > tolerance or
          abs(bottom - y - (new_bottom - v)) > tolerance ->
        :resized

      abs(x - u) > tolerance or abs(y - v) > tolerance ->
        :moved

      true ->
        :unchanged
    end
  end

  defp change(pair, subject, action, original, revised) do
    type = if subject == :vector or action in [:moved, :resized], do: :layout, else: :image

    %{
      type: type,
      subject: subject,
      action: action,
      original: side(original, pair.original),
      revised: side(revised, pair.revised)
    }
  end

  defp side(item, page) do
    if item do
      item
      |> Map.take([:rect, :width, :height, :encoded?, :paint])
      |> Map.put(:page, page)
      |> Map.put(:fingerprint, Base.encode16(item.key, case: :lower))
    end
  end
end
