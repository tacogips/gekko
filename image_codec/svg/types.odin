#+build darwin
// Renders a restricted, self-contained SVG with public AppKit image APIs.
package gekko_image_svg

import codec ".."
import "markup"

Report :: markup.Report
Reason :: markup.Reason
inspect :: markup.inspect

Options :: struct {
	box:    [2]u32,       // required; the drawing fits proportionally inside this box
	limits: codec.Limits,
	layout: codec.Layout, // RGBA or BGRA with premultiplied or straight alpha
	cancel: codec.Cancel,
}
