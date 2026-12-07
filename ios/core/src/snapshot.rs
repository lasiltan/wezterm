//! Turns pane lines into styled text runs that the Swift side draws.
use mux::pane::Pane;
use serde::Serialize;
use wezterm_cell::{Intensity, Underline};
use wezterm_surface::{CursorShape, CursorVisibility, Line};
use wezterm_term::color::ColorPalette;

pub const BOLD: u8 = 1;
pub const ITALIC: u8 = 2;
pub const UNDERLINE: u8 = 4;
pub const STRIKE: u8 = 8;
pub const WIDE: u8 = 16;
pub const DIM: u8 = 32;

/// Colors are 0xRRGGBBAA.
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct Run {
    pub t: String,
    pub fg: u32,
    pub bg: u32,
    pub f: u8,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct Row {
    pub runs: Vec<Run>,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct Cursor {
    pub x: usize,
    pub y: i64,
    pub shape: &'static str,
    pub visible: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct Snapshot {
    pub top: i64,
    pub rows: Vec<Row>,
    pub cursor: Cursor,
    pub cols: usize,
    pub viewport_rows: usize,
    pub scrollback_top: i64,
    pub physical_top: i64,
    pub alt_screen: bool,
    /// Default background, for the area after a line's last cell.
    pub bg: u32,
}

fn to_u32(c: wezterm_term::color::SrgbaTuple) -> u32 {
    let (r, g, b, a) = c.to_srgb_u8();
    u32::from_be_bytes([r, g, b, a])
}

pub fn build_rows(lines: &[Line], palette: &ColorPalette, reverse_video: bool) -> Vec<Row> {
    lines
        .iter()
        .map(|line| {
            let mut runs: Vec<Run> = vec![];
            for cell in line.visible_cells() {
                let attrs = cell.attrs();
                let mut fg = to_u32(palette.resolve_fg(attrs.foreground()));
                let mut bg = to_u32(palette.resolve_bg(attrs.background()));
                if attrs.reverse() != reverse_video {
                    std::mem::swap(&mut fg, &mut bg);
                }
                let mut f = 0;
                match attrs.intensity() {
                    Intensity::Bold => f |= BOLD,
                    Intensity::Half => f |= DIM,
                    Intensity::Normal => {}
                }
                if attrs.italic() {
                    f |= ITALIC;
                }
                if attrs.underline() != Underline::None {
                    f |= UNDERLINE;
                }
                if attrs.strikethrough() {
                    f |= STRIKE;
                }
                if cell.width() > 1 {
                    f |= WIDE;
                }
                match runs.last_mut() {
                    Some(r) if r.fg == fg && r.bg == bg && r.f == f => r.t.push_str(cell.str()),
                    _ => runs.push(Run {
                        t: cell.str().to_string(),
                        fg,
                        bg,
                        f,
                    }),
                }
            }
            Row { runs }
        })
        .collect()
}

pub fn snapshot(pane: &dyn Pane, top: Option<i64>, rows: usize) -> Snapshot {
    let dims = pane.get_dimensions();
    let lo = dims.scrollback_top as i64;
    let hi = dims.physical_top as i64 + dims.viewport_rows as i64;
    let start = top.unwrap_or(dims.physical_top as i64).clamp(lo, hi);
    let end = start.saturating_add(rows as i64).min(hi);

    let (first, lines) = pane.get_lines(start as isize..end as isize);
    let cur = pane.get_cursor_position();
    let palette = pane.palette();
    // Same swap as build_rows does for a default-attribute cell.
    let bg = if dims.reverse_video {
        palette.foreground
    } else {
        palette.background
    };
    let shape = match cur.shape {
        CursorShape::BlinkingBar | CursorShape::SteadyBar => "bar",
        CursorShape::BlinkingUnderline | CursorShape::SteadyUnderline => "underline",
        _ => "block",
    };
    Snapshot {
        top: first as i64,
        rows: build_rows(&lines, &palette, dims.reverse_video),
        cursor: Cursor {
            x: cur.x,
            y: cur.y as i64,
            shape,
            visible: cur.visibility == CursorVisibility::Visible,
        },
        cols: dims.cols,
        viewport_rows: dims.viewport_rows,
        scrollback_top: lo,
        physical_top: dims.physical_top as i64,
        alt_screen: pane.is_alt_screen_active(),
        bg: to_u32(bg),
    }
}

#[cfg(test)]
mod test {
    use super::*;
    use mux::domain::DomainId;
    use mux::pane::{
        CachePolicy, ForEachPaneLogicalLine, LogicalLine, PaneId, WithPaneLines,
    };
    use mux::renderable::{RenderableDimensions, StableCursorPosition};
    use parking_lot::{MappedMutexGuard, Mutex};
    use rangeset::RangeSet;
    use std::ops::Range;
    use termwiz::surface::SequenceNo;
    use url::Url;
    use wezterm_cell::CellAttributes;
    use wezterm_term::StableRowIndex;
    use wezterm_term::color::{ColorAttribute, SrgbaTuple};
    use wezterm_term::{KeyCode, KeyModifiers, MouseEvent, TerminalSize};

    fn line(text: &str, attrs: &CellAttributes) -> Line {
        Line::from_text(text, attrs, 1, None)
    }

    fn red() -> CellAttributes {
        let mut a = CellAttributes::default();
        a.set_foreground(ColorAttribute::PaletteIndex(1));
        a
    }

    fn blue() -> CellAttributes {
        let mut a = CellAttributes::default();
        a.set_foreground(ColorAttribute::PaletteIndex(4));
        a
    }

    fn u(c: SrgbaTuple) -> u32 {
        to_u32(c)
    }

    #[test]
    fn snapshot_merges_equal_style_runs() {
        let rows = build_rows(&[line("ab", &red())], &ColorPalette::default(), false);
        assert_eq!(rows[0].runs.len(), 1);
        assert_eq!(rows[0].runs[0].t, "ab");
    }

    #[test]
    fn snapshot_splits_on_color_change() {
        let p = ColorPalette::default();
        let mut l = line("a", &red());
        l.append_line(line("b", &blue()), 1);
        let rows = build_rows(&[l], &p, false);
        let runs = &rows[0].runs;
        assert_eq!(runs.len(), 2);
        assert_eq!(runs[0].fg, u(p.resolve_fg(ColorAttribute::PaletteIndex(1))));
        assert_eq!(runs[1].fg, u(p.resolve_fg(ColorAttribute::PaletteIndex(4))));
    }

    #[test]
    fn snapshot_default_colors_resolve_from_palette() {
        let p = ColorPalette::default();
        let rows = build_rows(&[line("a", &CellAttributes::default())], &p, false);
        assert_eq!(rows[0].runs[0].fg, u(p.foreground));
        assert_eq!(rows[0].runs[0].bg, u(p.background));
    }

    #[test]
    fn snapshot_reverse_swaps_colors() {
        let p = ColorPalette::default();
        let mut a = CellAttributes::default();
        a.set_reverse(true);
        let l = [line("a", &a)];
        let r = &build_rows(&l, &p, false)[0].runs[0];
        assert_eq!((r.fg, r.bg), (u(p.background), u(p.foreground)));
        let r = &build_rows(&l, &p, true)[0].runs[0];
        assert_eq!((r.fg, r.bg), (u(p.foreground), u(p.background)));
    }

    #[test]
    fn snapshot_wide_cell_takes_two_columns() {
        let rows = build_rows(
            &[line("界x", &CellAttributes::default())],
            &ColorPalette::default(),
            false,
        );
        let runs = &rows[0].runs;
        assert_eq!(runs.len(), 2);
        assert_eq!(runs[0].t, "界");
        assert_ne!(runs[0].f & WIDE, 0);
        assert_eq!(runs[1].f & WIDE, 0);
        let cols: usize = runs
            .iter()
            .map(|r| r.t.chars().count() * if r.f & WIDE != 0 { 2 } else { 1 })
            .sum();
        assert_eq!(cols, 3);
    }

    struct FakePane {
        lines: Mutex<Vec<Line>>,
    }

    impl Pane for FakePane {
        fn pane_id(&self) -> PaneId {
            0
        }
        fn get_cursor_position(&self) -> StableCursorPosition {
            StableCursorPosition::default()
        }
        fn get_current_seqno(&self) -> SequenceNo {
            0
        }
        fn get_changed_since(
            &self,
            _: Range<StableRowIndex>,
            _: SequenceNo,
        ) -> RangeSet<StableRowIndex> {
            unimplemented!()
        }
        fn with_lines_mut(&self, _: Range<StableRowIndex>, _: &mut dyn WithPaneLines) {
            unimplemented!()
        }
        fn for_each_logical_line_in_stable_range_mut(
            &self,
            _: Range<StableRowIndex>,
            _: &mut dyn ForEachPaneLogicalLine,
        ) {
            unimplemented!()
        }
        fn get_logical_lines(&self, _: Range<StableRowIndex>) -> Vec<LogicalLine> {
            unimplemented!()
        }
        fn get_lines(&self, r: Range<StableRowIndex>) -> (StableRowIndex, Vec<Line>) {
            let lines = self.lines.lock();
            let s = r.start as usize;
            let e = (r.end as usize).min(lines.len());
            (r.start, lines[s..e].to_vec())
        }
        fn get_dimensions(&self) -> RenderableDimensions {
            RenderableDimensions {
                cols: 10,
                viewport_rows: 24,
                scrollback_rows: 24,
                physical_top: 0,
                scrollback_top: 0,
                ..Default::default()
            }
        }
        fn get_title(&self) -> String {
            unimplemented!()
        }
        fn send_paste(&self, _: &str) -> anyhow::Result<()> {
            unimplemented!()
        }
        fn reader(&self) -> anyhow::Result<Option<Box<dyn std::io::Read + Send>>> {
            Ok(None)
        }
        fn writer(&self) -> MappedMutexGuard<'_, dyn std::io::Write> {
            unimplemented!()
        }
        fn resize(&self, _: TerminalSize) -> anyhow::Result<()> {
            unimplemented!()
        }
        fn mouse_event(&self, _: MouseEvent) -> anyhow::Result<()> {
            unimplemented!()
        }
        fn is_dead(&self) -> bool {
            false
        }
        fn palette(&self) -> ColorPalette {
            ColorPalette::default()
        }
        fn domain_id(&self) -> DomainId {
            0
        }
        fn is_mouse_grabbed(&self) -> bool {
            false
        }
        fn is_alt_screen_active(&self) -> bool {
            false
        }
        fn get_current_working_dir(&self, _: CachePolicy) -> Option<Url> {
            None
        }
        fn key_down(&self, _: KeyCode, _: KeyModifiers) -> anyhow::Result<()> {
            unimplemented!()
        }
        fn key_up(&self, _: KeyCode, _: KeyModifiers) -> anyhow::Result<()> {
            unimplemented!()
        }
    }

    #[test]
    fn snapshot_clamps_range_to_scrollback() {
        let pane = FakePane {
            lines: Mutex::new(vec![line("x", &CellAttributes::default()); 24]),
        };
        let s = snapshot(&pane, Some(-50), 10);
        assert_eq!(s.top, 0);
        assert_eq!(s.rows.len(), 10);
    }

    #[test]
    fn snapshot_bg_is_palette_background() {
        let pane = FakePane {
            lines: Mutex::new(vec![line("x", &CellAttributes::default()); 24]),
        };
        let s = snapshot(&pane, None, 10);
        assert_eq!(s.bg, u(ColorPalette::default().background));
    }
}
