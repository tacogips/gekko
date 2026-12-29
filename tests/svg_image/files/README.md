# Matplotlib SVG fixtures

Matplotlib 3.11.2 generated both SVGs and the corresponding PNG reference images.
The SVGs have only the `dc:date` metadata line removed. Matplotlib rendered the
reference PNGs with Agg at 72 dpi, giving 504 × 360 pixels.

Both figures use `plt.figure(figsize=(7, 5))` and `a = f.add_subplot()`.

- `matplotlib_imshow` uses `x = np.linspace(0, 10, 60)` and `a.imshow(np.outer(x, x))`.
- `matplotlib_hatch` uses `a.bar(range(5), [3, 1, 4, 1, 5], hatch="//")`.
