package positive
import ax "../../../../accessibility"
main :: proc() {
 bridge: ax.Bridge
 _, _ = ax.next_press(&bridge)
}
