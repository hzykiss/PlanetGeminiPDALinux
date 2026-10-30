#!/usr/bin/env python3
"""Full-screen touch visualiser: shows where the compositor thinks a touch
landed (i.e. after the output transform) and logs it with a timestamp.

Tap the four corners: the crosshair + the highlighted grid cell tell you (and
/tmp/mapped.log tells me) the mapped position.  Escape or SIGTERM quits.
"""
import time

import gi

gi.require_version("Gdk", "3.0")
gi.require_version("Gtk", "3.0")
from gi.repository import Gdk, Gtk  # noqa: E402

LOG = "/tmp/mapped.log"
CELLS = [
    ["TL", "TC", "TR"],
    ["ML", "CC", "MR"],
    ["BL", "BC", "BR"],
]


def log(kind, x, y, extra=""):
    with open(LOG, "a") as f:
        f.write(f"{time.strftime('%H:%M:%S')} {kind} x={x:.0f} y={y:.0f} {extra}\n")


class Viz(Gtk.Window):
    def __init__(self):
        super().__init__(title="touchviz")
        self.set_default_size(2160, 1080)
        self.fullscreen()
        self.marks = []          # list of (x, y, cell)
        self.last = None
        self.connect("destroy", Gtk.main_quit)
        self.connect("key-press-event", self.on_key)

        self.area = Gtk.DrawingArea()
        self.area.set_can_focus(True)
        self.area.connect("draw", self.on_draw)
        self.add(self.area)
        self.area.add_events(Gdk.EventMask.TOUCH_MASK)
        for ev in ("button-press-event", "touch-event", "motion-notify-event"):
            self.area.connect(ev, self.on_point)

        # gestures also fire for touch (GDK emulates them from MT events)
        for name in ("drag-begin", "drag-update"):
            g = Gtk.GestureDrag.new(self.area)
            g.connect(name, self.on_gesture)
            g.set_propagation_phase(Gtk.PropagationPhase.CAPTURE)

        self.show_all()
        log("start", 0, 0)

    def on_key(self, _w, ev):
        if ev.keyval == Gdk.KEY_Escape:
            log("quit", 0, 0)
            Gtk.main_quit()
        return False

    def on_gesture(self, gesture, ox, oy):
        # ox/oy are relative to the drag start; the *start* point is what we want
        ok, sx, sy = gesture.get_start_point()
        if not ok:
            return
        self.record(sx, sy, "gesture")

    def on_point(self, _w, ev):
        if ev.type in (Gdk.EventType.BUTTON_PRESS, Gdk.EventType.TOUCH_BEGIN,
                       Gdk.EventType.MOTION_NOTIFY):
            self.record(ev.x, ev.y, ev.type.value_nick)
        return False

    def record(self, x, y, kind):
        cell = CELLS[min(int(y * 3 / self.get_allocated_height() or 1), 2)][
            min(int(x * 3 / self.get_allocated_width() or 1), 2)
        ]
        # throttle: ignore repeats within 3 px of the previous mark
        if self.last and abs(self.last[0] - x) < 3 and abs(self.last[1] - y) < 3:
            return
        self.last = (x, y)
        self.marks.append((x, y, cell))
        log(kind, x, y, f"cell={cell}")
        self.area.queue_draw()

    def on_draw(self, _w, cr):
        w = self.area.get_allocated_width()
        h = self.area.get_allocated_height()
        cr.set_source_rgba(0.06, 0.08, 0.12, 1)
        cr.paint()
        # grid
        cr.set_source_rgba(0.35, 0.45, 0.65, 0.6)
        cr.set_line_width(2)
        for i in (1, 2):
            cr.move_to(w * i / 3, 0)
            cr.line_to(w * i / 3, h)
            cr.move_to(0, h * i / 3)
            cr.line_to(w, h * i / 3)
        cr.stroke()
        # labels
        cr.set_source_rgba(0.7, 0.8, 0.95, 0.75)
        cr.select_font_face("Sans", 0, 1)
        cr.set_font_size(64)
        for r in range(3):
            for c in range(3):
                lbl = CELLS[r][c]
                cr.move_to(w * (c + 0.5) / 3 - 40, h * (r + 0.5) / 3)
                cr.show_text(lbl)
        # marks
        for i, (x, y, cell) in enumerate(self.marks):
            cr.set_source_rgba(1, 0.35, 0.45, 1)
            cr.set_line_width(6)
            cr.move_to(x - 40, y)
            cr.line_to(x + 40, y)
            cr.move_to(x, y - 40)
            cr.line_to(x, y + 40)
            cr.stroke()
            cr.set_source_rgba(1, 1, 1, 0.9)
            cr.set_font_size(28)
            cr.move_to(x + 48, y - 24)
            cr.show_text(f"{i + 1}:{cell} {int(x)},{int(y)}")
        return False


Viz()
Gtk.main()
