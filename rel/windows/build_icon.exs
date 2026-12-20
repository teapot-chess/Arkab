# Draws rel/windows/Arkab.ico and rel/macos/Arkab-icon.png from the mark
# in priv/logo/mark.svg.
#
# The mark is seven squares on a 24-unit grid; they are redrawn here rather
# than rendered from the SVG, because that needs a renderer nobody has
# installed and seven rectangles do not. If the mark changes, the squares
# below change with it - the script checks that the SVG still holds the ones
# it knows, and stops when it does not.
#
#     elixir rel/windows/build_icon.exs
#
# Pure Elixir (zero dependencies). Both files are committed: the launcher's
# resource script and `vpk pack --icon` want the .ico, and
# rel/macos/build_app.sh wants the PNG.

defmodule ArkabIconBuilder do
  @here __DIR__
  @mark Path.expand("../../priv/logo/mark.svg", @here)

  @ink {27, 27, 26, 255}
  @accent {122, 46, 30, 255}
  @paper {255, 255, 255, 255}
  @clear {0, 0, 0, 0}

  # (x, y) of each 6x6 square, in the SVG's own units.
  # Seven squares round a hole; the accent one is the middle of the top row.
  @dark [{2, 2}, {16, 2}, {2, 9}, {16, 9}, {2, 16}, {16, 16}]
  @light [{9, 2}]

  @rects Enum.map(@dark, fn {x, y} -> {x + 2, y + 2, x + 8, y + 8, @ink} end) ++
           Enum.map(@light, fn {x, y} -> {x + 2, y + 2, x + 8, y + 8, @accent} end)

  @sub 8
  @sub_total @sub * @sub

  def run do
    check_mark!()

    sizes = [16, 24, 32, 48, 64, 128, 256]
    frames = Enum.map(sizes, fn s -> {s, encode_png(s, s, render_tile(s))} end)
    ico_path = Path.join(@here, "Arkab.ico")
    File.write!(ico_path, encode_ico(frames))
    IO.puts("wrote #{ico_path}")

    png_path = Path.expand("../macos/Arkab-icon.png", @here)
    File.write!(png_path, encode_png(1024, 1024, render_mac_canvas()))
    IO.puts("wrote #{png_path}")
  end

  defp check_mark! do
    svg = File.read!(@mark)

    found =
      Regex.scan(~r/<rect x="(\d+)" y="(\d+)" width="6"/, svg)
      |> Enum.map(fn [_, x, y] -> {String.to_integer(x), String.to_integer(y)} end)
      |> MapSet.new()

    expected = MapSet.new(@dark ++ @light)

    if found != expected do
      raise "#{@mark} no longer has the squares this script draws: #{inspect(Enum.sort(found))}"
    end
  end

  defp render_tile(size) do
    step = 28.0 / size

    for py <- 0..(size - 1) do
      y0 = py * step
      y1 = (py + 1) * step

      row =
        for px <- 0..(size - 1), into: <<>> do
          x0 = px * step
          x1 = (px + 1) * step
          {r, g, b, a} = sample_pixel(x0, y0, x1, y1)
          <<r, g, b, a>>
        end

      <<0, row::binary>>
    end
  end

  defp render_mac_canvas do
    # macOS draws its icons inside a margin (824 of 1024).
    tile_rows = render_tile(824)
    blank_row = <<0>> <> :binary.copy(<<0, 0, 0, 0>>, 1024)
    pad = :binary.copy(<<0, 0, 0, 0>>, 100)

    top = List.duplicate(blank_row, 100)

    middle =
      Enum.map(tile_rows, fn <<0, rgba::binary>> ->
        <<0, pad::binary, rgba::binary, pad::binary>>
      end)

    bottom = List.duplicate(blank_row, 100)
    top ++ middle ++ bottom
  end

  defp sample_pixel(x0, y0, x1, y1) do
    case uniform_colour(x0, y0, x1, y1) do
      {:uniform, colour} ->
        colour

      :mixed ->
        dx = (x1 - x0) / @sub
        dy = (y1 - y0) / @sub
        {sr, sg, sb, sa} = supersample(x0, y0, dx, dy, 0, 0, 0, 0, 0)

        if sa == 0 do
          @clear
        else
          {
            div(sr + div(sa, 2), sa),
            div(sg + div(sa, 2), sa),
            div(sb + div(sa, 2), sa),
            div(sa + div(@sub_total, 2), @sub_total)
          }
        end
    end
  end

  defp supersample(_x0, _y0, _dx, _dy, @sub, sr, sg, sb, sa), do: {sr, sg, sb, sa}

  defp supersample(x0, y0, dx, dy, sy, sr, sg, sb, sa) do
    y = y0 + (sy + 0.5) * dy
    {sr, sg, sb, sa} = supersample_x(x0, dx, y, 0, sr, sg, sb, sa)
    supersample(x0, y0, dx, dy, sy + 1, sr, sg, sb, sa)
  end

  defp supersample_x(_x0, _dx, _y, @sub, sr, sg, sb, sa), do: {sr, sg, sb, sa}

  defp supersample_x(x0, dx, y, sx, sr, sg, sb, sa) do
    x = x0 + (sx + 0.5) * dx
    {r, g, b, a} = point_colour(x, y)
    supersample_x(x0, dx, y, sx + 1, sr + r * a, sg + g * a, sb + b * a, sa + a)
  end

  defp uniform_colour(x0, y0, x1, y1) do
    cond do
      in_rounded_corner_box?(x0, y0, x1, y1) ->
        :mixed

      true ->
        case rect_coverage(x0, y0, x1, y1, @rects) do
          :none -> {:uniform, @paper}
          {:full, colour} -> {:uniform, colour}
          :partial -> :mixed
        end
    end
  end

  defp in_rounded_corner_box?(x0, y0, x1, y1) do
    (x0 < 4.0 or x1 > 24.0) and (y0 < 4.0 or y1 > 24.0)
  end

  defp rect_coverage(_x0, _y0, _x1, _y1, []), do: :none

  defp rect_coverage(x0, y0, x1, y1, [{rx0, ry0, rx1, ry1, colour} | rest]) do
    cond do
      x0 >= rx0 and x1 <= rx1 and y0 >= ry0 and y1 <= ry1 ->
        {:full, colour}

      x1 <= rx0 or x0 >= rx1 or y1 <= ry0 or y0 >= ry1 ->
        rect_coverage(x0, y0, x1, y1, rest)

      true ->
        :partial
    end
  end

  defp point_colour(x, y) do
    if inside_rounded_rect?(x, y) do
      rect_point(x, y, @rects)
    else
      @clear
    end
  end

  defp inside_rounded_rect?(x, y) do
    cx =
      cond do
        x < 4.0 -> 4.0 - x
        x > 24.0 -> x - 24.0
        true -> 0.0
      end

    cy =
      cond do
        y < 4.0 -> 4.0 - y
        y > 24.0 -> y - 24.0
        true -> 0.0
      end

    cx * cx + cy * cy <= 16.0
  end

  defp rect_point(_x, _y, []), do: @paper

  defp rect_point(x, y, [{rx0, ry0, rx1, ry1, colour} | rest]) do
    if x >= rx0 and x < rx1 and y >= ry0 and y < ry1,
      do: colour,
      else: rect_point(x, y, rest)
  end

  defp encode_png(w, h, scanlines) do
    ihdr = <<w::32-big, h::32-big, 8, 6, 0, 0, 0>>
    idat = :zlib.compress(scanlines)

    <<137, 80, 78, 71, 13, 10, 26, 10>> <>
      png_chunk("IHDR", ihdr) <>
      png_chunk("IDAT", idat) <>
      png_chunk("IEND", <<>>)
  end

  defp png_chunk(type, data) do
    crc = :erlang.crc32([type, data])
    <<byte_size(data)::32-big, type::binary-size(4), data::binary, crc::32-big>>
  end

  defp encode_ico(frames) do
    header = <<0::16-little, 1::16-little, length(frames)::16-little>>
    base_offset = 6 + length(frames) * 16

    {entries, _offset} =
      Enum.map_reduce(frames, base_offset, fn {size, png}, offset ->
        dim = if size == 256, do: 0, else: size
        entry = <<dim, dim, 0, 0, 1::16-little, 32::16-little, byte_size(png)::32-little, offset::32-little>>
        {entry, offset + byte_size(png)}
      end)

    IO.iodata_to_binary([header, entries, Enum.map(frames, &elem(&1, 1))])
  end
end

ArkabIconBuilder.run()
