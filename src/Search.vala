/*
 * Search: the find bar (Terminal.search_*), and Matcher: the clickable
 * patterns (Terminal.match_*), both with VTE's behaviour.
 *
 * Search is libghostty's: literal, case-insensitive, over the scrollback
 * too. While a needle is set, it is kept up to date from a low-priority
 * idle, a slice at a time, starting when the needle is set and again after
 * each batch of output, so a big scrollback never holds up a frame.
 *
 * Directions are VTE's: find_next moves down, toward newer output, and
 * starts at the top of the scrollback; find_previous moves up and starts at
 * the bottom. libghostty indexes matches the other way round (0 is the
 * newest) and always wraps, so the ends are checked here when wrap-around
 * is off. A find first finishes whatever searching is left, synchronously,
 * as VTE's own search does: the first match from the top is not known until
 * the whole scrollback has been seen. The found match becomes the
 * terminal's selection, and libghostty scrolls it into view.
 */
namespace GhosttyGtk {
    internal class Search : Object {
        /* How long one idle dispatch may search for. */
        private const int64 SLICE_US = 2000;

        private unowned Terminal terminal;
        private bool active = false;
        private bool wrap_around = false;
        /* Output arrived since the search last saw the terminal. */
        private bool changed = false;
        private uint idle_id = 0;

        public Search (Terminal terminal) {
            this.terminal = terminal;
        }

        /* Null, or an empty pattern, ends the search. */
        public void set_regex (Regex? regex) {
            var needle = regex != null ? regex.literal : null;
            active = needle != null && needle != "";
            terminal.engine.search_set_needle (active ? needle : null);
            if (active) {
                schedule ();
            } else {
                stop ();
            }
        }

        public void set_wrap_around (bool wrap) {
            wrap_around = wrap;
        }

        /* The terminal's contents changed. */
        public void contents_changed () {
            if (active) {
                changed = true;
                schedule ();
            }
        }

        /* Down (newer) for next, up (older) for previous. */
        public bool find (bool older) {
            if (!active) {
                return false;
            }
            var engine = terminal.engine;
            stop ();
            changed = false;
            engine.search_finish ();
            var total = engine.search_total;
            if (total == 0) {
                return false;
            }
            size_t index = 0;
            if (!wrap_around && engine.search_selected_index (out index)) {
                if (older ? index + 1 >= total : index == 0) {
                    return false;
                }
            }
            if (!engine.search_select (older) || !engine.search_show_selected ()) {
                return false;
            }
            terminal.search_selected ();
            return true;
        }

        public void stop () {
            if (idle_id != 0) {
                Source.remove (idle_id);
                idle_id = 0;
            }
        }

        private void schedule () {
            if (idle_id == 0) {
                idle_id = Idle.add (step, Priority.LOW);
            }
        }

        private bool step () {
            var was_changed = changed;
            changed = false;
            if (terminal.engine.search_step (was_changed, SLICE_US)) {
                idle_id = 0;
                return Source.REMOVE;
            }
            return Source.CONTINUE;
        }
    }

    /*
     * The links under the pointer: OSC 8 hyperlinks the program set, and the
     * patterns registered with match_add_regex (), tried in the order they
     * were added, over the text of the line under the pointer: its row and
     * the rows soft-wrapped onto it, so a long URL is one match. A hard line
     * break ends a line.
     */
    /* A link and the cells it covers, from (start_row, start_col) up to, not
     * including, end_col of end_row. Rows are absolute. */
    internal class Link : Object {
        public string uri;
        public int tag = -1;
        public string? cursor_name = null;
        public long start_row;
        public int start_col;
        public long end_row;
        public int end_col;

        public bool same (Link other) {
            return uri == other.uri && start_row == other.start_row && start_col == other.start_col
                   && end_row == other.end_row && end_col == other.end_col;
        }
    }

    internal class Matcher : Object {
        private class Entry {
            public int tag;
            public GLib.Regex regex;
            public string? cursor_name = null;
        }

        /* How far a soft-wrapped line is followed either way. */
        private const int MAX_WRAPPED_ROWS = 64;

        private unowned Terminal terminal;
        private List<Entry> entries = new List<Entry> ();
        private int next_tag = 0;

        private bool pointer_inside = false;
        private double pointer_x = 0;
        private double pointer_y = 0;
        /* The cursor to put back when the pointer leaves a link. */
        private Gdk.Cursor? plain_cursor = null;

        /* The link under the pointer, which is underlined; null for none. */
        public Link? hovered { get; private set; default = null; }

        public Matcher (Terminal terminal) {
            this.terminal = terminal;
            var motion = new Gtk.EventControllerMotion ();
            motion.motion.connect (on_motion);
            motion.leave.connect (on_leave);
            terminal.add_controller (motion);
        }

        /* -1 for a pattern made with Regex.for_search, as VTE refuses it. */
        public int add (Regex regex) {
            return_val_if_fail (regex.compiled != null, -1);
            var entry = new Entry ();
            entry.tag = next_tag++;
            entry.regex = regex.compiled;
            entries.append (entry);
            update ();
            return entry.tag;
        }

        public void set_cursor_name (int tag, string? cursor_name) {
            foreach (var entry in entries) {
                if (entry.tag == tag) {
                    entry.cursor_name = cursor_name;
                }
            }
        }

        public void remove_all () {
            entries = new List<Entry> ();
            update ();
        }

        /* The link covering the cell at (x, y), widget pixels; tag is its
         * pattern's tag, -1 for an OSC 8 hyperlink or none. */
        public string? check (double x, double y, out int tag) {
            var link = find (x, y);
            tag = link != null ? link.tag : -1;
            return link != null ? link.uri : null;
        }

        /* The pointer is at (x, y): underlines the link there, if any. */
        public void hover (double x, double y) {
            pointer_inside = true;
            pointer_x = x;
            pointer_y = y;
            update ();
        }

        public void leave () {
            pointer_inside = false;
            update ();
        }

        /* Looks again under the pointer, as the screen may have changed. */
        public void update () {
            var link = pointer_inside ? find (pointer_x, pointer_y) : null;
            if (link == null ? hovered == null : hovered != null && link.same (hovered)) {
                return;
            }
            var uri_changed = (link != null ? link.uri : null) != (hovered != null ? hovered.uri : null);
            if (hovered == null) {
                plain_cursor = terminal.get_cursor ();
            }
            hovered = link;
            if (link != null && link.cursor_name != null) {
                terminal.set_cursor_from_name (link.cursor_name);
            } else {
                terminal.set_cursor (plain_cursor);
            }
            if (uri_changed) {
                terminal.notify_property ("hovered-link");
            }
            terminal.queue_draw ();
        }

        private Link? find (double x, double y) {
            var cw = double.max (terminal.get_char_width (), 1);
            var ch = double.max (terminal.get_char_height (), 1);
            var col = (long) Math.floor (x / cw);
            var row = (long) Math.floor (y / ch);
            var engine = terminal.engine;
            if (col < 0 || col >= engine.cols || row < 0 || row >= engine.rows) {
                return null;
            }
            var abs_row = engine.viewport_top + row;
            var uri = engine.hyperlink_at (abs_row, (int) col);
            return uri != null ? hyperlink (uri, abs_row, (int) col) : match (abs_row, (int) col);
        }

        /* The run of cells around (row, col) that link to uri. */
        private Link hyperlink (string uri, long row, int col) {
            var engine = terminal.engine;
            var link = new Link ();
            link.uri = uri;
            link.cursor_name = "pointer";

            long r = row;
            int c = col;
            while (true) {
                long before_row = c > 0 ? r : r - 1;
                int before_col = c > 0 ? c - 1 : (int) engine.cols - 1;
                if ((c == 0 && (r <= row - MAX_WRAPPED_ROWS || !engine.row_wrapped (before_row)))
                    || engine.hyperlink_at (before_row, before_col) != uri) {
                    break;
                }
                r = before_row;
                c = before_col;
            }
            link.start_row = r;
            link.start_col = c;

            r = row;
            c = col;
            while (true) {
                var at_end = c + 1 >= (int) engine.cols;
                long after_row = at_end ? r + 1 : r;
                int after_col = at_end ? 0 : c + 1;
                if ((at_end && (r >= row + MAX_WRAPPED_ROWS || !engine.row_wrapped (r)))
                    || engine.hyperlink_at (after_row, after_col) != uri) {
                    break;
                }
                r = after_row;
                c = after_col;
            }
            link.end_row = r;
            link.end_col = c + 1;
            return link;
        }

        /* The match of a registered pattern that covers (abs_row, col). */
        private Link? match (long abs_row, int col) {
            if (entries.length () == 0) {
                return null;
            }
            var engine = terminal.engine;
            // The whole soft-wrapped line the cell is in, so a URL longer
            // than the terminal is wide is still one match.
            var first = abs_row;
            while (first > abs_row - MAX_WRAPPED_ROWS && engine.row_wrapped (first - 1)) {
                first--;
            }
            var last = abs_row;
            while (last < abs_row + MAX_WRAPPED_ROWS && engine.row_wrapped (last)) {
                last++;
            }
            var line = new StringBuilder ();
            // The byte in the line where each cell starts, row after row
            var cells = new Array<int> ();
            var cols = (int) engine.cols;
            var at = -1;
            for (var r = first; r <= last; r++) {
                int[] offsets;
                var text = engine.row_text (r, out offsets);
                if (offsets.length <= cols) {
                    return null;
                }
                if (r == abs_row) {
                    at = (int) line.len + offsets[col];
                }
                for (var c = 0; c < cols; c++) {
                    int offset = (int) line.len + offsets[c];
                    cells.append_val (offset);
                }
                line.append (text);
            }
            if (at < 0) {
                return null;
            }
            var text = line.str;
            foreach (unowned Entry entry in entries) {
                MatchInfo info;
                if (!entry.regex.match (text, 0, out info)) {
                    continue;
                }
                while (info.matches ()) {
                    int start, end;
                    if (info.fetch_pos (0, out start, out end) && start <= at && at < end) {
                        var link = new Link ();
                        link.uri = info.fetch (0);
                        link.tag = entry.tag;
                        link.cursor_name = entry.cursor_name;
                        var from = 0;
                        while (from < cells.length - 1 && cells.index (from) < start) {
                            from++;
                        }
                        var to = from;
                        while (to < cells.length && cells.index (to) < end) {
                            to++;
                        }
                        link.start_row = first + from / cols;
                        link.start_col = from % cols;
                        link.end_row = first + (to - 1) / cols;
                        link.end_col = (to - 1) % cols + 1;
                        return link;
                    }
                    try {
                        info.next ();
                    } catch (RegexError e) {
                        break;
                    }
                }
            }
            return null;
        }

        private void on_motion (Gtk.EventControllerMotion controller, double x, double y) {
            hover (x, y);
        }

        private void on_leave () {
            leave ();
        }
    }
}
