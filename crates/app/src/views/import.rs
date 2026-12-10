use super::grid::{contain_rect, cover_uv};
use super::titlebar_pad;
use crate::app::{ImportPhase, PhotoApp};
use crate::theme::{bold, font};
use crate::widgets::{self, Icon};
use chrono::NaiveDate;
use eframe::egui::{self, pos2, vec2, Align2, Color32, Id, Rect, Sense, Stroke, StrokeKind, Ui, UiBuilder};
use photoorg_core::{format, template};
use std::collections::BTreeSet;

/// Multi-selection state for the SD card / folder import grid.
///
/// Clicking toggles an individual photo (preserving prior selections like checkboxes) and anchors
/// subsequent `Shift+click` range selection. Consecutive `Shift+click`s expand or shrink the
/// active range from `range_base` without disturbing earlier disjoint selections.
#[derive(Clone, Debug, Default)]
pub struct ImportSelection {
    pub ids: BTreeSet<usize>,
    /// Group index of the anchor tile for `Shift+click` range selection.
    pub anchor: Option<usize>,
    /// Whether the anchor click checked (`true`) or unchecked (`false`).
    pub anchor_checked: bool,
    /// Selection snapshot immediately after the last non-Shift click.
    pub range_base: Option<BTreeSet<usize>>,
    /// Non-imported group index currently under the pointer (for Shift range preview).
    pub hovered: Option<usize>,
}

impl ImportSelection {
    pub fn is_empty(&self) -> bool {
        self.ids.is_empty()
    }

    pub fn len(&self) -> usize {
        self.ids.len()
    }

    pub fn contains(&self, gi: usize) -> bool {
        self.ids.contains(&gi)
    }

    pub fn clear(&mut self) {
        self.ids.clear();
        self.anchor = None;
        self.anchor_checked = true;
        self.range_base = None;
    }

    /// Handle clicking group `gi` in `visible` display order.
    pub fn click(&mut self, gi: usize, visible: &[usize], is_selectable: impl Fn(usize) -> bool, shift: bool) {
        if !is_selectable(gi) {
            return;
        }
        if shift {
            let target_vi = visible.iter().position(|&x| x == gi);
            let anchor_vi = self.anchor.and_then(|a| visible.iter().position(|&x| x == a));
            if let (Some(av), Some(tv)) = (anchor_vi, target_vi) {
                let base = self.range_base.clone().unwrap_or_else(|| self.ids.clone());
                let select = if base.is_empty() && !self.anchor_checked { true } else { self.anchor_checked };
                self.anchor_checked = select;
                self.ids = base;
                let (lo, hi) = (av.min(tv), av.max(tv));
                for &g in &visible[lo..=hi] {
                    if !is_selectable(g) {
                        continue;
                    }
                    if select {
                        self.ids.insert(g);
                    } else {
                        self.ids.remove(&g);
                    }
                }
                return;
            }
        }
        let checked = if self.ids.remove(&gi) {
            false
        } else {
            self.ids.insert(gi);
            true
        };
        self.anchor = Some(gi);
        self.anchor_checked = checked;
        self.range_base = Some(self.ids.clone());
    }

    /// Toggle all selectable items of one day header on or off.
    pub fn toggle_day(&mut self, selectable_day: &[usize]) {
        if selectable_day.is_empty() {
            return;
        }
        let all = selectable_day.iter().all(|g| self.ids.contains(g));
        for &g in selectable_day {
            if all {
                self.ids.remove(&g);
            } else {
                self.ids.insert(g);
            }
        }
        self.anchor = None;
        self.range_base = None;
    }

    /// Select every visible item that has not been imported yet (`⌘/Ctrl+A`).
    pub fn select_all(&mut self, visible: &[usize], is_selectable: impl Fn(usize) -> bool) {
        for &g in visible {
            if is_selectable(g) {
                self.ids.insert(g);
            }
        }
        self.anchor = None;
        self.range_base = None;
    }

    /// Visible index range `(lo_vi, hi_vi, selecting)` to preview while Shift is held over a tile.
    pub fn preview_range(&self, visible: &[usize], shift: bool) -> Option<(usize, usize, bool)> {
        if !shift {
            return None;
        }
        let av = self.anchor.and_then(|a| visible.iter().position(|&x| x == a))?;
        let hv = self.hovered.and_then(|h| visible.iter().position(|&x| x == h))?;
        let base_empty = self.range_base.as_ref().map_or(self.ids.is_empty(), BTreeSet::is_empty);
        let selecting = self.anchor_checked || base_empty;
        Some((av.min(hv), av.max(hv), selecting))
    }
}

impl PhotoApp {
    pub fn import_view(&mut self, ui: &mut Ui) {
        let pal = self.pal;
        let ctx = ui.ctx().clone();
        if self.import.is_none() {
            self.view = crate::app::MainView::Library;
            return;
        }
        if self.lib.is_none() {
            ui.centered_and_justified(|ui| ui.label("먼저 라이브러리 폴더를 선택하세요."));
            return;
        }
        let full = ui.available_rect_before_wrap();

        // Header: right action buttons first, title / path truncated in what is left.
        let head_h = 64.0 + titlebar_pad();
        let head = Rect::from_min_size(full.min, vec2(full.width(), head_h));
        let hresp = ui.interact(head, Id::unique("import-head"), Sense::click_and_drag());
        if cfg!(target_os = "macos") && hresp.drag_started() {
            ctx.send_viewport_cmd(egui::ViewportCommand::StartDrag);
        }
        ui.painter().rect_filled(head, 0.0, pal.toolbar_bg);
        widgets::separator_h(ui, head, &pal);
        let hb = Rect::from_min_max(
            pos2(head.left() + 18.0, head.top() + titlebar_pad()),
            pos2(head.right() - 16.0, head.bottom()),
        );
        let narrow = hb.width() < 760.0;
        let sess = self.import.as_ref().unwrap();
        let mut rui = ui.new_child(
            UiBuilder::new()
                .max_rect(Rect::from_min_max(pos2(hb.left() + 140.0, hb.top()), hb.max))
                .layout(egui::Layout::right_to_left(egui::Align::Center)),
        );
        rui.spacing_mut().item_spacing.x = 8.0;
        let mut start: Option<bool> = None;
        let mut cancel = false;
        let mut eject = false;
        let mut show_imported = false;
        match &sess.phase {
            ImportPhase::Ready | ImportPhase::Done => {
                let new = sess.summary.as_ref().map(|s| s.new_groups).unwrap_or(0);
                let has_sel = !sess.sel.is_empty();
                if has_sel {
                    if widgets::primary_button(
                        &mut rui,
                        &format!("선택 항목 가져오기 ({})", format::count(sess.sel.len())),
                        &pal,
                        true,
                    )
                    .clicked()
                    {
                        start = Some(true);
                    }
                    let all_label = if narrow {
                        format!("모두 가져오기 ({})", format::count(new))
                    } else {
                        format!("새 항목 모두 가져오기 ({})", format::count(new))
                    };
                    if new > 0 && widgets::secondary_button(&mut rui, &all_label, &pal).clicked() {
                        start = Some(false);
                    }
                } else if widgets::primary_button(
                    &mut rui,
                    &format!("새 항목 모두 가져오기 ({})", format::count(new)),
                    &pal,
                    new > 0,
                )
                .clicked()
                {
                    start = Some(false);
                }
                if sess.volume.is_some() && widgets::secondary_button(&mut rui, "추출", &pal).clicked() {
                    eject = true;
                }
                if matches!(sess.phase, ImportPhase::Done)
                    && widgets::secondary_button(&mut rui, "가져온 사진 보기", &pal).clicked()
                {
                    show_imported = true;
                }
            }
            ImportPhase::Running if widgets::secondary_button(&mut rui, "중단", &pal).clicked() => {
                cancel = true;
            }
            _ => {}
        }
        let tools_left = rui.min_rect().left();
        let p = ui.painter();
        widgets::paint_icon(
            p,
            Rect::from_center_size(pos2(hb.left() + 12.0, hb.center().y), egui::Vec2::splat(22.0)),
            if sess.volume.is_some() { Icon::Card } else { Icon::Folder },
            pal.accent,
        );
        let title_x = hb.left() + 34.0;
        let title_max_w = (tools_left - 14.0 - title_x).max(40.0);
        let lib_name = self.lib.as_ref().map(|s| s.lib.root.display().to_string()).unwrap_or_default();
        for (text, f, color, dy) in [
            (format!("가져오기 · {}", sess.label), bold(16.0), pal.text, -9.0),
            (format!("{}  →  {}", sess.source.display(), lib_name), font(11.5), pal.text2, 11.0),
        ] {
            let mut job = egui::text::LayoutJob::simple_singleline(text, f, color);
            job.wrap = egui::text::TextWrapping::truncate_at_width(title_max_w);
            let g = p.layout_job(job);
            p.galley(pos2(title_x, hb.center().y + dy - g.size().y / 2.0), g, color);
        }

        let mut y = head.bottom();
        // Options / progress strip.
        let strip_h = match sess.phase {
            ImportPhase::Running => 74.0,
            _ if full.width() < 880.0 => 122.0,
            _ => 96.0,
        };
        let strip = Rect::from_min_size(pos2(full.left(), y), vec2(full.width(), strip_h));
        ui.painter().rect_filled(strip, 0.0, pal.panel_bg);
        widgets::separator_h(ui, strip, &pal);
        y = strip.bottom();
        let inner = strip.shrink2(vec2(20.0, 10.0));
        let mut sui = ui.new_child(UiBuilder::new().max_rect(inner).layout(egui::Layout::top_down(egui::Align::Min)));
        let sess = self.import.as_ref().unwrap();
        match &sess.phase {
            ImportPhase::Running => {
                let pr = sess.progress.clone();
                let label = if pr.files_total == 0 {
                    "준비 중…".to_string()
                } else {
                    format!(
                        "{} / {} 파일  ·  {} / {}  ·  {}/s{}",
                        format::count(pr.files_done),
                        format::count(pr.files_total),
                        format::bytes(pr.bytes_done),
                        format::bytes(pr.bytes_total),
                        format::bytes(pr.speed() as u64),
                        pr.eta().map(|e| format!("  ·  남은 시간 {}", format::duration(e))).unwrap_or_default()
                    )
                };
                sui.label(egui::RichText::new("복사 · 검증 · 정리 · 썸네일 생성 중").font(bold(13.0)));
                sui.label(egui::RichText::new(label).font(font(12.0)).color(pal.text2));
                sui.add_space(6.0);
                let (bar, _) = sui.allocate_exact_size(vec2(inner.width(), 6.0), Sense::hover());
                sui.painter().rect_filled(bar, 3.0, pal.control_bg);
                sui.painter().rect_filled(
                    Rect::from_min_size(bar.min, vec2(bar.width() * pr.fraction(), 6.0)),
                    3.0,
                    pal.accent,
                );
                if !pr.current.is_empty() {
                    sui.label(egui::RichText::new(&pr.current).font(font(10.5)).color(pal.text3));
                }
            }
            _ => {
                let mut opts = self.cfg.import.clone();
                let combo_w = if inner.width() < 740.0 { 205.0 } else { 250.0 };
                sui.horizontal(|ui| {
                    ui.label(egui::RichText::new("폴더 구조").font(font(12.5)).color(pal.text2));
                    egui::ComboBox::from_id_salt("folder-tpl")
                        .width(combo_w)
                        .selected_text(
                            template::FOLDER_PRESETS
                                .iter()
                                .find(|p| p.template == opts.folder_template)
                                .map(|p| p.label)
                                .unwrap_or(&opts.folder_template),
                        )
                        .show_ui(ui, |ui| {
                            for pr in template::FOLDER_PRESETS {
                                ui.selectable_value(&mut opts.folder_template, pr.template.to_string(), pr.label);
                            }
                        });
                    ui.add_space(10.0);
                    ui.label(egui::RichText::new("파일 이름").font(font(12.5)).color(pal.text2));
                    egui::ComboBox::from_id_salt("file-tpl")
                        .width(combo_w)
                        .selected_text(
                            template::FILE_PRESETS
                                .iter()
                                .find(|p| p.template == opts.file_template)
                                .map(|p| p.label)
                                .unwrap_or(&opts.file_template),
                        )
                        .show_ui(ui, |ui| {
                            for pr in template::FILE_PRESETS {
                                ui.selectable_value(&mut opts.file_template, pr.template.to_string(), pr.label);
                            }
                        });
                });
                sui.add_space(4.0);
                sui.horizontal_wrapped(|ui| {
                    ui.spacing_mut().item_spacing.x = 12.0;
                    ui.spacing_mut().item_spacing.y = 4.0;
                    widgets::switch(ui, &mut opts.jpeg_only, "JPEG만 가져오기", &pal).on_hover_text(
                        "RAW 파일은 건너뛰고 JPEG만 빠르게 가져옵니다. 나중에 끄면 RAW만 추가로 붙일 수 있습니다.",
                    );
                    ui.add_enabled_ui(!opts.jpeg_only, |ui| {
                        let mut raw_sub = !opts.raw_subfolder.is_empty();
                        if widgets::switch(ui, &mut raw_sub, "RAW는 ‘RAW’ 하위 폴더에", &pal).changed() {
                            opts.raw_subfolder = if raw_sub { "RAW".into() } else { String::new() };
                        }
                    });
                    widgets::switch(ui, &mut opts.include_videos, "동영상 포함", &pal);
                    widgets::switch(ui, &mut opts.verify, "복사 후 체크섬 검증", &pal);
                    widgets::switch(ui, &mut self.cfg.eject_after_import, "완료 후 카드 추출", &pal);
                });
                sui.add_space(2.0);
                sui.add(
                    egui::Label::new(
                        egui::RichText::new(format!("예: {}", self.example_destination()))
                            .font(font(11.0))
                            .color(pal.text3),
                    )
                    .truncate(),
                );
                if opts != self.cfg.import {
                    let videos_changed = opts.include_videos != self.cfg.import.include_videos;
                    let jpeg_only_changed = opts.jpeg_only != self.cfg.import.jpeg_only;
                    self.cfg.import = opts;
                    self.cfg.save();
                    if videos_changed {
                        if let Some(s) = &self.import {
                            let (src, vol) = (s.source.clone(), s.volume.clone());
                            self.import = None;
                            self.start_scan(src, vol);
                        }
                    } else if jpeg_only_changed {
                        if let Some(s) = &mut self.import {
                            if let Some(scan) = &s.scan {
                                let imp = &self.cfg.import;
                                s.summary = Some(scan.summary_for(imp));
                                s.sel.ids.retain(|&gi| {
                                    scan.groups
                                        .get(gi)
                                        .is_some_and(|g| g.has_included_files(imp) && !g.is_imported_for(imp))
                                });
                                s.sel.anchor = None;
                                s.sel.range_base = None;
                            }
                        }
                    }
                }
            }
        }

        // Summary line: right controls / status first, left summary truncated in remaining space.
        let sess = self.import.as_ref().unwrap();
        let sum_rect = Rect::from_min_size(pos2(full.left(), y), vec2(full.width(), 40.0));
        y = sum_rect.bottom();
        let mut clear_sel = false;
        let mut hide_changed: Option<bool> = None;
        let mut right_left = sum_rect.right() - 20.0;
        let sp = ui.painter().clone();
        if let Some(r) = &sess.result {
            let txt = format!(
                "완료: 새 사진 {}개 · 파일 {}개 ({}) · {}{}{}",
                format::count(r.assets_added),
                format::count(r.files_copied),
                format::bytes(r.bytes_copied),
                format::duration(r.elapsed),
                if r.duplicates > 0 { format!(" · 중복 {}개 건너뜀", r.duplicates) } else { String::new() },
                if r.failures.is_empty() { String::new() } else { format!(" · 실패 {}개", r.failures.len()) }
            );
            let col = if r.failures.is_empty() { pal.success } else { pal.danger };
            let g = sp.layout_no_wrap(txt, bold(12.5), col);
            right_left = sum_rect.right() - 20.0 - g.size().x;
            sp.galley(pos2(right_left, sum_rect.center().y - g.size().y / 2.0), g, col);
        } else if matches!(sess.phase, ImportPhase::Ready | ImportPhase::Done) {
            let sel_n = sess.sel.len();
            let sel_bytes: u64 = if sel_n == 0 {
                0
            } else {
                let imp = &self.cfg.import;
                sess.scan.as_ref().map_or(0, |scan| {
                    sess.sel
                        .ids
                        .iter()
                        .filter_map(|&gi| scan.groups.get(gi))
                        .flat_map(|g| g.included_files(imp))
                        .filter(|f| f.existing.is_none())
                        .map(|f| f.size)
                        .sum()
                })
            };
            let has_imported = sess.summary.as_ref().is_some_and(|s| s.imported_groups > 0);
            let has_new = sess.summary.as_ref().is_some_and(|s| s.new_groups > 0);
            let mut hide = sess.hide_imported;
            let right_area = Rect::from_min_max(
                pos2(sum_rect.left() + 180.0, sum_rect.top()),
                pos2(sum_rect.right() - 18.0, sum_rect.bottom()),
            );
            let mut rui = ui.new_child(
                UiBuilder::new().max_rect(right_area).layout(egui::Layout::right_to_left(egui::Align::Center)),
            );
            rui.spacing_mut().item_spacing.x = 12.0;
            if has_imported && widgets::switch(&mut rui, &mut hide, "가져온 항목 숨기기", &pal).changed() {
                hide_changed = Some(hide);
            }
            if sel_n > 0 {
                if rui
                    .add(
                        egui::Button::new(egui::RichText::new("선택 해제").font(font(12.0)).color(pal.text2))
                            .frame(false),
                    )
                    .on_hover_text("선택 해제 (Esc)")
                    .clicked()
                {
                    clear_sel = true;
                }
                let txt = format!("{}개 선택 · {}", format::count(sel_n), format::bytes(sel_bytes));
                rui.label(egui::RichText::new(txt).font(bold(12.0)).color(pal.accent));
            } else if has_new && sum_rect.width() >= 760.0 {
                rui.label(
                    egui::RichText::new("클릭: 선택  ·  Shift+클릭: 범위 선택  ·  ⌘/Ctrl+A: 전체")
                        .font(font(11.5))
                        .color(pal.text3),
                );
            }
            let min_x = rui.min_rect().left();
            if min_x < right_left {
                right_left = min_x;
            }
        }
        let left_x = sum_rect.left() + 20.0;
        let left_max_w = (right_left - 14.0 - left_x).max(60.0);
        let draw_left = |text: String, f: egui::FontId, col: Color32| {
            let mut job = egui::text::LayoutJob::simple_singleline(text, f, col);
            job.wrap = egui::text::TextWrapping::truncate_at_width(left_max_w);
            let g = sp.layout_job(job);
            sp.galley(pos2(left_x, sum_rect.center().y - g.size().y / 2.0), g, col);
        };
        match &sess.phase {
            ImportPhase::Scanning { done, total } => {
                let t = if *total == 0 {
                    "파일을 찾는 중…".to_string()
                } else {
                    format!("메타데이터 읽는 중… {done} / {total}")
                };
                draw_left(t, font(13.0), pal.text2);
            }
            ImportPhase::Failed(e) => {
                draw_left(format!("오류: {e}"), font(13.0), pal.danger);
            }
            _ => {
                if let Some(s) = &sess.summary {
                    let mut parts =
                        vec![format!("새 항목 {}개", format::count(s.new_groups)), format::bytes(s.new_bytes)];
                    if s.raw_pairs > 0 {
                        parts.push(format!("RAW+JPEG {}쌍", format::count(s.raw_pairs)));
                    }
                    if s.skipped_non_jpeg > 0 {
                        parts.push(format!("JPEG 없음 {}개 제외", format::count(s.skipped_non_jpeg)));
                    }
                    if let (Some(a), Some(b)) = (s.first, s.last) {
                        parts.push(if a.date() == b.date() {
                            format::date_medium(a.date())
                        } else {
                            format!("{} – {}", format::date_medium(a.date()), format::date_medium(b.date()))
                        });
                    }
                    if s.imported_groups > 0 {
                        parts.push(format!("이미 가져옴 {}개", format::count(s.imported_groups)));
                    }
                    let cams: Vec<String> = s.cameras.iter().take(3).map(|(c, n)| format!("{c} {n}")).collect();
                    if !cams.is_empty() {
                        parts.push(cams.join(", "));
                    }
                    draw_left(parts.join("  ·  "), font(12.5), pal.text);
                }
            }
        }
        if let Some(hide) = hide_changed {
            self.import.as_mut().unwrap().hide_imported = hide;
        }
        if clear_sel {
            self.import.as_mut().unwrap().sel.clear();
        }

        // Grid of card contents.
        let grid_rect = Rect::from_min_max(pos2(full.left(), y), full.max);
        let mut gui = ui.new_child(UiBuilder::new().max_rect(grid_rect));
        self.import_grid(&mut gui);

        if let Some(only) = start {
            self.start_import(&ctx, only);
        }
        if cancel {
            if let Some(s) = &self.import {
                s.cancel.store(true, std::sync::atomic::Ordering::Relaxed);
            }
        }
        if eject {
            if let Some(v) = self.import.as_ref().and_then(|s| s.volume.clone()) {
                self.eject(&v);
            }
        }
        if show_imported {
            let id = self.lib.as_ref().and_then(|s| s.index.imports.first().map(|i| i.id));
            if let Some(id) = id {
                self.select_side(crate::app::SideSel::Import(id));
            }
        }
        let _ = (Color32::WHITE, Stroke::NONE);
    }

    fn import_grid(&mut self, ui: &mut Ui) {
        let pal = self.pal;
        let import_opts = self.cfg.import.clone();
        let Some(sess) = &mut self.import else { return };
        let Some(scan) = sess.scan.clone() else { return };
        let modifiers = ui.input(|i| i.modifiers);
        // Visible items grouped by day.
        sess.visible = (0..scan.groups.len())
            .filter(|&i| {
                let g = &scan.groups[i];
                g.has_included_files(&import_opts) && !(sess.hide_imported && g.is_imported_for(&import_opts))
            })
            .collect();
        let width = ui.available_width() - 4.0;
        let tile = 118.0;
        let gap = 6.0;
        let pad = 18.0;
        let cols = (((width - pad * 2.0) + gap) / (tile + gap)).floor().max(1.0) as usize;
        // Build rows: (y, kind) kind = header(date) or tiles(range in visible)
        let mut rows: Vec<(f32, Option<NaiveDate>, usize, usize)> = Vec::new();
        let mut y = 8.0;
        let mut s = 0;
        while s < sess.visible.len() {
            let d = scan.groups[sess.visible[s]].meta.captured_at.map(|t| t.date()).unwrap_or_default();
            let mut e = s + 1;
            while e < sess.visible.len()
                && scan.groups[sess.visible[e]].meta.captured_at.map(|t| t.date()).unwrap_or_default() == d
            {
                e += 1;
            }
            rows.push((y, Some(d), s, e));
            y += 34.0;
            let mut k = s;
            while k < e {
                let ke = (k + cols).min(e);
                rows.push((y, None, k, ke));
                y += tile + gap;
                k = ke;
            }
            y += 6.0;
            s = e;
        }
        let height = y + 20.0;
        let preview_range = sess.sel.preview_range(&sess.visible, modifiers.shift);
        let anchor_gi = sess.sel.anchor;
        let thumbs = sess.thumbs.as_mut();
        let Some(thumbs) = thumbs else { return };
        let mut clicked: Vec<usize> = Vec::new();
        let mut select_day: Option<(usize, usize)> = None;
        let mut new_hovered: Option<usize> = None;
        egui::ScrollArea::vertical()
            .id_salt(("import-grid", sess.source.clone()))
            .auto_shrink([false, false])
            .show_viewport(ui, |ui, vp| {
                ui.set_height(height);
                ui.set_width(width);
                let o = ui.max_rect().min;
                let p = ui.painter().clone();
                for &(ry, date, a, b) in &rows {
                    let h = if date.is_some() { 34.0 } else { tile };
                    if ry + h < vp.min.y || ry > vp.max.y {
                        continue;
                    }
                    if let Some(d) = date {
                        p.text(
                            pos2(o.x + pad, o.y + ry + 18.0),
                            Align2::LEFT_CENTER,
                            format::date_long(d),
                            bold(14.0),
                            pal.text,
                        );
                        let new_ids: Vec<usize> = (a..b)
                            .map(|i| sess.visible[i])
                            .filter(|&gi| !scan.groups[gi].is_imported_for(&import_opts))
                            .collect();
                        let txt = format!("{}개 · 새 항목 {}개", b - a, new_ids.len());
                        let g = p.layout_no_wrap(format::date_long(d), bold(14.0), pal.text);
                        p.text(
                            pos2(o.x + pad + g.size().x + 10.0, o.y + ry + 18.0),
                            Align2::LEFT_CENTER,
                            txt,
                            font(11.5),
                            pal.text2,
                        );
                        if !new_ids.is_empty() {
                            let all_sel = new_ids.iter().all(|g| sess.sel.contains(*g));
                            let sr =
                                Rect::from_min_size(pos2(o.x + width - pad - 76.0, o.y + ry + 6.0), vec2(76.0, 24.0));
                            let resp = ui.interact(sr, Id::unique(("selday", d)), Sense::click());
                            p.text(
                                sr.right_center(),
                                Align2::RIGHT_CENTER,
                                if all_sel { "선택 해제" } else { "모두 선택" },
                                font(12.0),
                                if resp.hovered() { pal.text } else { pal.accent },
                            );
                            if resp.clicked() {
                                select_day = Some((a, b));
                            }
                        }
                        continue;
                    }
                    for (col, vi) in (a..b).enumerate() {
                        let gi = sess.visible[vi];
                        let g = &scan.groups[gi];
                        let imported = g.is_imported_for(&import_opts);
                        let rect = Rect::from_min_size(
                            pos2(o.x + pad + col as f32 * (tile + gap), o.y + ry),
                            egui::Vec2::splat(tile),
                        );
                        let resp = ui.interact(rect, Id::unique(("src", gi)), Sense::click());
                        p.rect_filled(rect, 6.0, pal.placeholder);
                        if let Some(t) = thumbs.get(gi) {
                            let r = contain_rect(t.size(), rect.shrink(4.0));
                            let _ = cover_uv;
                            p.image(t.id(), r, Rect::from_min_max(pos2(0.0, 0.0), pos2(1.0, 1.0)), Color32::WHITE);
                        } else if g.is_video() {
                            widgets::paint_icon(
                                &p,
                                Rect::from_center_size(rect.center(), egui::Vec2::splat(34.0)),
                                Icon::Video,
                                pal.text3,
                            );
                        } else {
                            p.text(rect.center(), Align2::CENTER_CENTER, &g.stem, font(10.5), pal.text3);
                        }
                        let fmt = g.formats_for(&import_opts);
                        let label = photoorg_core::media::formats::label(fmt);
                        widgets::badge(
                            &p,
                            rect.right_top() + vec2(-5.0, 5.0),
                            Align2::RIGHT_TOP,
                            label,
                            8.0,
                            Color32::from_black_alpha(150),
                            Color32::WHITE,
                        );
                        if let Some(r) = g.meta.rating.filter(|r| *r > 0) {
                            widgets::paint_stars(&p, rect.left_bottom() + vec2(5.0, -5.0), r, 9.0, pal.star, true);
                        }
                        if imported {
                            p.rect_filled(rect, 6.0, Color32::from_black_alpha(130));
                            widgets::badge(
                                &p,
                                rect.center(),
                                Align2::CENTER_CENTER,
                                "가져옴",
                                10.0,
                                pal.success.gamma_multiply(0.9),
                                Color32::WHITE,
                            );
                        } else if resp.hovered() {
                            new_hovered = Some(gi);
                        }
                        let sel = sess.sel.contains(gi);
                        let in_preview = !imported && preview_range.is_some_and(|(lo, hi, _)| vi >= lo && vi <= hi);
                        if sel {
                            p.rect_stroke(rect, 6.0, Stroke::new(3.0, pal.accent), StrokeKind::Inside);
                            let c = rect.right_bottom() - vec2(14.0, 14.0);
                            p.circle_filled(c, 9.0, pal.accent);
                            widgets::paint_icon(
                                &p,
                                Rect::from_center_size(c, egui::Vec2::splat(12.0)),
                                Icon::Check,
                                Color32::WHITE,
                            );
                        } else if resp.hovered() && !imported {
                            p.rect_stroke(rect, 6.0, Stroke::new(1.5, pal.text3), StrokeKind::Inside);
                        }
                        if in_preview {
                            let selecting = preview_range.is_none_or(|(_, _, s)| s);
                            let col = if selecting { pal.accent } else { pal.danger };
                            if selecting && !sel {
                                p.rect_filled(rect, 6.0, col.gamma_multiply(0.14));
                                p.rect_stroke(
                                    rect,
                                    6.0,
                                    Stroke::new(2.0, col.gamma_multiply(0.75)),
                                    StrokeKind::Inside,
                                );
                            } else if !selecting && sel {
                                p.rect_filled(rect, 6.0, col.gamma_multiply(0.18));
                                p.rect_stroke(
                                    rect,
                                    6.0,
                                    Stroke::new(2.0, col.gamma_multiply(0.85)),
                                    StrokeKind::Inside,
                                );
                            }
                        }
                        if modifiers.shift && anchor_gi == Some(gi) && !imported {
                            p.rect_stroke(rect.shrink(4.0), 3.0, Stroke::new(1.5, Color32::WHITE), StrokeKind::Inside);
                        }
                        let resp = resp.on_hover_text(format!(
                            "{}\n{}\n{}",
                            g.included_files(&import_opts).map(|f| f.name.clone()).collect::<Vec<_>>().join(" + "),
                            g.meta.captured_at.map(format::datetime_ko).unwrap_or_default(),
                            g.meta.camera().unwrap_or_default()
                        ));
                        if resp.clicked() && !imported {
                            clicked.push(gi);
                        }
                    }
                }
                // prefetch
                for &(ry, date, a, b) in &rows {
                    if date.is_none() && ry > vp.max.y && ry < vp.max.y + vp.height() {
                        for &gi in &sess.visible[a..b] {
                            thumbs.prefetch(gi);
                        }
                    }
                }
            });
        sess.sel.hovered = new_hovered;
        for gi in clicked {
            sess.sel.click(gi, &sess.visible, |i| !scan.groups[i].is_imported_for(&import_opts), modifiers.shift);
        }
        if let Some((a, b)) = select_day {
            let ids: Vec<usize> = (a..b)
                .map(|vi| sess.visible[vi])
                .filter(|&gi| !scan.groups[gi].is_imported_for(&import_opts))
                .collect();
            sess.sel.toggle_day(&ids);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn set(xs: &[usize]) -> BTreeSet<usize> {
        xs.iter().copied().collect()
    }

    #[test]
    fn shift_click_selects_range_and_skips_imported() {
        let visible: Vec<usize> = (0..10).collect();
        let imported = |gi: usize| gi == 3 || gi == 4;
        let selectable = |gi: usize| !imported(gi);
        let mut sel = ImportSelection::default();

        sel.click(1, &visible, selectable, false);
        assert_eq!(sel.ids, set(&[1]));

        // Shift+click forward across already-imported items 3 and 4.
        sel.click(6, &visible, selectable, true);
        assert_eq!(sel.ids, set(&[1, 2, 5, 6]));

        // Consecutive Shift+click shrinks the active range cleanly.
        sel.click(2, &visible, selectable, true);
        assert_eq!(sel.ids, set(&[1, 2]));

        // Reverse Shift+click from anchor 1 to 0.
        sel.click(0, &visible, selectable, true);
        assert_eq!(sel.ids, set(&[0, 1]));
    }

    #[test]
    fn shift_click_preserves_disjoint_ranges_and_supports_range_deselect() {
        let visible: Vec<usize> = (0..12).collect();
        let all = |_: usize| true;
        let mut sel = ImportSelection::default();

        // First range: 1..=3
        sel.click(1, &visible, all, false);
        sel.click(3, &visible, all, true);
        assert_eq!(sel.ids, set(&[1, 2, 3]));

        // Second disjoint range: 7..=10 (first range stays intact)
        sel.click(7, &visible, all, false);
        sel.click(10, &visible, all, true);
        assert_eq!(sel.ids, set(&[1, 2, 3, 7, 8, 9, 10]));

        // Shrink second range to 7..=8 without touching 1..=3
        sel.click(8, &visible, all, true);
        assert_eq!(sel.ids, set(&[1, 2, 3, 7, 8]));

        // Uncheck 2, then Shift+click 7 to remove 2..=7 while keeping 1 and 8
        sel.click(2, &visible, all, false);
        assert_eq!(sel.ids, set(&[1, 3, 7, 8]));
        sel.click(7, &visible, all, true);
        assert_eq!(sel.ids, set(&[1, 8]));
    }

    #[test]
    fn shift_click_works_after_hiding_imported_or_unchecking_only_item() {
        let visible_hidden: Vec<usize> = vec![0, 2, 5, 7, 9];
        let all = |_: usize| true;
        let mut sel = ImportSelection::default();

        // Click 0, uncheck 0 (now empty), then Shift+click 5 -> selects 0, 2, 5
        sel.click(0, &visible_hidden, all, false);
        sel.click(0, &visible_hidden, all, false);
        assert!(sel.is_empty());
        sel.click(5, &visible_hidden, all, true);
        assert_eq!(sel.ids, set(&[0, 2, 5]));

        // Shift+click without any anchor selects just that item and sets anchor
        sel.clear();
        sel.click(7, &visible_hidden, all, true);
        assert_eq!(sel.ids, set(&[7]));
        assert_eq!(sel.anchor, Some(7));
    }

    #[test]
    fn day_toggle_select_all_and_preview_range() {
        let visible: Vec<usize> = (0..6).collect();
        let selectable = |gi: usize| gi != 2;
        let mut sel = ImportSelection::default();

        sel.toggle_day(&[0, 1, 3]);
        assert_eq!(sel.ids, set(&[0, 1, 3]));
        sel.toggle_day(&[0, 1, 3]);
        assert!(sel.is_empty());

        sel.select_all(&visible, selectable);
        assert_eq!(sel.ids, set(&[0, 1, 3, 4, 5]));

        sel.clear();
        sel.click(1, &visible, selectable, false);
        sel.hovered = Some(4);
        assert_eq!(sel.preview_range(&visible, false), None);
        assert_eq!(sel.preview_range(&visible, true), Some((1, 4, true)));
    }
}
