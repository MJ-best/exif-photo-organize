//! Screens and panels.

mod filters;
pub(crate) mod grid;
pub(crate) mod import;
mod info;
mod sidebar;
mod toolbar;
mod viewer;

use crate::app::{Hud, MainView, PhotoApp, SideSel};
use crate::config::ThemePref;
use crate::theme::{bold, font};
use crate::widgets::{self, Icon};
use eframe::egui::{self, pos2, vec2, Color32, Frame, Margin, Rect, Sense, Ui};
use photoorg_core::format;
use photoorg_core::template;

pub const SIDEBAR_W: f32 = 232.0;
/// Height of the strip under the photos where action feedback (별점, 픽, 테마) appears, so it
/// never covers a photo.
pub const STATUS_H: f32 = 34.0;
pub const INFO_W: f32 = 300.0;

/// Extra top padding on macOS where the title bar is merged into the window content.
pub fn titlebar_pad() -> f32 {
    if cfg!(target_os = "macos") {
        28.0
    } else {
        0.0
    }
}

impl PhotoApp {
    pub fn draw(&mut self, ui: &mut Ui) {
        let pal = self.pal;
        egui::Panel::left("sidebar")
            .exact_size(SIDEBAR_W)
            .resizable(false)
            .show_separator_line(false)
            .frame(Frame::new().fill(pal.sidebar_bg).inner_margin(Margin { left: 10, right: 10, top: 0, bottom: 8 }))
            .show(ui, |ui| self.sidebar(ui));

        let show_info = self.cfg.show_info && self.view == MainView::Library && self.lib.is_some();
        if show_info {
            egui::Panel::right("info")
                .exact_size(INFO_W)
                .resizable(false)
                .show_separator_line(false)
                .frame(Frame::new().fill(pal.panel_bg).inner_margin(Margin::same(0)))
                .show(ui, |ui| self.info_panel(ui));
        }

        egui::CentralPanel::no_frame().show(ui, |ui| {
            let r = ui.max_rect();
            self.central_rect = r;
            self.status_band = None;
            ui.painter().rect_filled(r, 0.0, pal.content_bg);
            // Hairline between sidebar and content.
            ui.painter().line_segment([r.left_top(), r.left_bottom()], egui::Stroke::new(1.0, pal.separator));
            if show_info {
                ui.painter().line_segment([r.right_top(), r.right_bottom()], egui::Stroke::new(1.0, pal.separator));
            }
            match self.view {
                MainView::Welcome => self.welcome(ui),
                MainView::Import => self.import_view(ui),
                MainView::Library => {
                    if self.viewer.is_some() {
                        self.viewer_view(ui);
                    } else {
                        self.toolbar(ui);
                        if self.show_filters || self.filter_active() {
                            self.filter_bar(ui);
                        }
                        if self.side == SideSel::All
                            && self.cfg.show_cull_guide
                            && self.lib.as_ref().is_some_and(|st| !st.index.assets.is_empty())
                        {
                            self.cull_guide_bar(ui);
                        }
                        if matches!(self.filter.cull, photoorg_core::filter::CullFilter::Candidates(_)) {
                            self.cull_bar(ui);
                        }
                        if matches!(self.filter.cull, photoorg_core::filter::CullFilter::Keepers(_)) {
                            self.keeper_bar(ui);
                        }
                        if matches!(self.filter.cull, photoorg_core::filter::CullFilter::Rejected) {
                            self.rejected_bar(ui);
                        }
                        if let Some(p) = self.works_bar_project() {
                            self.works_bar(ui, p);
                        }
                        if self.side.sends_to_project()
                            && self.lib.as_ref().is_some_and(|st| !st.index.projects.is_empty())
                        {
                            self.project_send_bar(ui);
                        }
                        self.browse(ui);
                    }
                }
            }
        });

        self.overlays(ui);
        if self.settings_open {
            self.settings(ui);
        }
        if self.guide_open {
            self.guide_dialog_ui(ui);
        }
        if self.export_dialog.is_some() {
            self.export_dialog_ui(ui);
        }
        if self.project_dialog.is_some() {
            self.project_dialog_ui(ui);
        }
        if self.works_dialog.is_some() {
            self.works_dialog_ui(ui);
        }
        if self.accuracy.open {
            self.accuracy_dialog_ui(ui);
        }
        if self.access_request.is_some() {
            self.access_dialog_ui(ui);
        }
        if self.delete.dialog.is_some() {
            self.delete_dialog_ui(ui);
        }
    }

    pub fn filter_active(&self) -> bool {
        let mut f = self.filter.clone();
        f.text.clear();
        // Sidebar presets are not shown as filter tokens.
        f.import_id = None;
        f != photoorg_core::Filter::default() && self.filter.active_count() > self.preset_filter_count()
    }

    fn preset_filter_count(&self) -> usize {
        use crate::app::SideSel::*;
        match self.side {
            // "보낸 사진 숨기기" of the send bar is not a filter token either.
            Rated | Picked => 1 + self.filter.project.is_some() as usize,
            // Not judged yet: no stars and not picked / rejected.
            Unrated => 2,
            Videos | Pairs | Camera(_) | Lens(_) => 1,
            Candidates | Keepers | Rejected | BurstBest | Scene(_) => 1,
            Project(_) | Theme(_) => 1,
            _ => 0,
        }
    }

    fn welcome(&mut self, ui: &mut Ui) {
        let pal = self.pal;
        let ctx = ui.ctx().clone();
        let rect = ui.max_rect();
        let card_w = 660.0_f32.min(rect.width() - 36.0).max(320.0);
        let pad = 24.0;
        let inner_w = (card_w - pad * 2.0).max(260.0);
        let top_pad = titlebar_pad() + 18.0;

        egui::ScrollArea::vertical().id_salt("welcome-scroll").auto_shrink([false, false]).show(ui, |ui| {
            ui.set_min_size(vec2(rect.width(), rect.height()));
            // Vertically centre when the viewport is taller than the card.
            let n_recent = self.cfg.recent_libraries.len().min(6);
            let guide_h = if inner_w >= 540.0 { 116.0 } else { 206.0 };
            let est_h = 286.0
                + guide_h
                + if self.lib_error.is_some() { 48.0 } else { 0.0 }
                + if n_recent > 0 { 32.0 + 24.0 * n_recent as f32 } else { 0.0 };
            let slack = ((rect.height() - est_h - top_pad) / 2.0).max(0.0);
            ui.add_space(top_pad + slack);

            ui.vertical_centered(|ui| {
                Frame::new()
                    .fill(pal.panel_bg)
                    .corner_radius(16.0)
                    .inner_margin(Margin::same(pad as i8))
                    .stroke(egui::Stroke::new(1.0, pal.separator))
                    .show(ui, |ui| {
                        ui.set_width(inner_w);
                        ui.vertical_centered(|ui| {
                            let (ir, _) = ui.allocate_exact_size(vec2(86.0, 86.0), Sense::hover());
                            crate::icon::paint_mascot(&ctx, ui.painter(), ir);
                            ui.add_space(6.0);
                            ui.label(egui::RichText::new("LOUPE").font(bold(23.0)));
                            ui.add_space(2.0);
                            ui.label(
                                egui::RichText::new(
                                    "사진가의 서랍, 사진을 고르는 시간 — SD 카드 정리부터 셀렉 · 작품 분류까지",
                                )
                                .font(font(12.5))
                                .color(pal.text2),
                            );
                            ui.add_space(14.0);
                            if let Some(e) = &self.lib_error {
                                ui.label(egui::RichText::new(e).color(pal.danger).font(font(12.5)));
                                ui.add_space(8.0);
                            }
                            if widgets::primary_button(ui, "라이브러리 폴더 선택…", &pal, true).clicked() {
                                self.choose_library(&ctx);
                            }
                            ui.add_space(4.0);
                            ui.label(
                                egui::RichText::new("사진을 보관할 폴더 (예: 외장하드/Photos). 없으면 새로 만듭니다.")
                                    .font(font(11.5))
                                    .color(pal.text3),
                            );
                        });

                        ui.add_space(16.0);
                        self.guide_flow_cards(ui, inner_w, true);

                        if !self.cfg.recent_libraries.is_empty() {
                            ui.add_space(14.0);
                            ui.vertical_centered(|ui| {
                                ui.label(egui::RichText::new("최근 라이브러리").font(bold(12.0)).color(pal.text2));
                                let recent: Vec<_> = self.cfg.recent_libraries.iter().take(6).cloned().collect();
                                for p in recent {
                                    let exists = p.exists();
                                    let txt =
                                        format!("{}{}", short_path(&p), if exists { "" } else { "  (연결 안 됨)" });
                                    let r = ui
                                        .add_enabled(
                                            exists,
                                            egui::Button::new(egui::RichText::new(txt).font(font(12.5))).frame(false),
                                        )
                                        .on_hover_text(p.display().to_string());
                                    if r.clicked() {
                                        self.open_library(&ctx, p, false);
                                    }
                                }
                            });
                        }
                    });
            });
            ui.add_space(18.0);
        });
    }

    /// "바다 사진집 › 새벽에 보냄 (3장)": where the photos went.
    fn theme_hud_text(&self, tag: u32, on: bool, n: usize) -> String {
        let (project, name) = self
            .lib
            .as_ref()
            .and_then(|st| {
                let t = st.index.tags.get(&tag)?;
                let p = t.project.and_then(|p| st.index.project(p)).map(|p| p.name.clone());
                Some((p.unwrap_or_default(), t.short_name().to_string()))
            })
            .unwrap_or_default();
        let count = if n > 1 { format!(" ({n}장)") } else { String::new() };
        if on {
            format!("{project} › {name}에 보냄{count}")
        } else {
            format!("{project} › {name}에서 뺌{count}")
        }
    }

    fn overlays(&mut self, ui: &mut Ui) {
        let pal = self.pal;
        let ctx = ui.ctx().clone();
        let screen = ctx.content_rect();
        let painter = ctx.layer_painter(egui::LayerId::new(egui::Order::Foreground, egui::Id::unique("overlays")));
        // Rating / flag / theme feedback: a small pill in the strip under the photos (never over
        // a photo), or at the bottom of the content when there is no strip.
        if let Some((hud, _)) = self.hud {
            let size = 13.5;
            // (icon and its colour, text): stars are drawn instead of text for ratings.
            let (icon, text) = match hud {
                Hud::Rating(0) => (None, "별점 지움".to_string()),
                Hud::Rating(_) => (None, String::new()),
                Hud::Flag(-1) => (Some((Icon::Reject, pal.danger)), "B컷 (거절)".to_string()),
                Hud::Flag(1) => (Some((Icon::Flag, pal.success)), "A컷 (픽)".to_string()),
                Hud::Flag(_) => (Some((Icon::Close, Color32::WHITE)), "표시 해제".to_string()),
                Hud::Theme(tag, on, n) => {
                    (Some((Icon::Tag, if on { pal.accent } else { Color32::WHITE })), self.theme_hud_text(tag, on, n))
                }
            };
            let g = painter.layout_no_wrap(text, bold(size), Color32::WHITE);
            let stars = matches!(hud, Hud::Rating(r) if r > 0);
            let content_w = if stars { 5.0 * 18.0 - 4.0 } else { g.size().x + if icon.is_some() { 22.0 } else { 0.0 } };
            let h = 26.0;
            let center = match self.status_band {
                Some(b) => b.center(),
                None if self.central_rect.is_positive() => {
                    pos2(self.central_rect.center().x, self.central_rect.bottom() - 12.0 - h / 2.0)
                }
                None => pos2(screen.center().x, screen.bottom() - 12.0 - h / 2.0),
            };
            let rect = Rect::from_center_size(center, vec2(content_w + 28.0, h));
            painter.rect_filled(rect, h / 2.0, pal.hud_bg);
            let mut x = rect.left() + 14.0;
            if let Hud::Rating(r) = hud {
                if r > 0 {
                    for i in 0..5u8 {
                        let c = pos2(x + 7.0 + i as f32 * 18.0, rect.center().y);
                        if i < r {
                            widgets::star_shape(&painter, c, 7.5, Some(pal.star), None);
                        } else {
                            widgets::star_shape(
                                &painter,
                                c,
                                7.5,
                                None,
                                Some(egui::Stroke::new(1.0, Color32::from_white_alpha(120))),
                            );
                        }
                    }
                }
            }
            if let Some((icon, color)) = icon {
                widgets::paint_icon(
                    &painter,
                    Rect::from_center_size(pos2(x + 8.0, rect.center().y), vec2(16.0, 16.0)),
                    icon,
                    color,
                );
                x += 22.0;
            }
            if !stars {
                painter.galley(pos2(x, rect.center().y - g.size().y / 2.0), g, Color32::WHITE);
            }
        }
        // Toasts (above the feedback strip).
        let mut y = self.status_band.map(|b| b.top() - 6.0).unwrap_or(screen.bottom() - 24.0);
        for t in self.toasts.iter().rev() {
            let g = painter.layout(t.text.clone(), font(13.0), Color32::WHITE, 520.0);
            let rect = Rect::from_center_size(
                pos2(screen.center().x + SIDEBAR_W / 2.0, y - g.size().y / 2.0 - 10.0),
                g.size() + vec2(32.0, 20.0),
            );
            painter.rect_filled(
                rect,
                10.0,
                if t.error {
                    pal.danger.gamma_multiply(0.95)
                } else {
                    Color32::from_rgba_unmultiplied(40, 40, 44, 235)
                },
            );
            painter.galley(rect.center() - g.size() / 2.0, g, Color32::WHITE);
            y = rect.top() - 8.0;
        }
    }

    fn settings(&mut self, ui: &mut Ui) {
        let pal = self.pal;
        let ctx = ui.ctx().clone();
        let modal = egui::Modal::new(egui::Id::unique("settings")).frame(
            Frame::new()
                .fill(pal.panel_bg)
                .corner_radius(14.0)
                .inner_margin(Margin::same(22))
                .stroke(egui::Stroke::new(1.0, pal.separator)),
        );
        let max_h = (ctx.content_rect().height() - 140.0).max(300.0);
        let resp = modal.show(&ctx, |ui| {
            ui.set_width(540.0);
            ui.label(egui::RichText::new("설정").font(bold(20.0)));
            ui.add_space(10.0);
            egui::ScrollArea::vertical().max_height(max_h).auto_shrink([false, true]).show(ui, |ui| {
                ui.label(egui::RichText::new("라이브러리").font(bold(13.0)).color(pal.text2));
                ui.horizontal(|ui| {
                    let p = self
                        .lib
                        .as_ref()
                        .map(|l| l.lib.root.display().to_string())
                        .unwrap_or_else(|| "선택 안 됨".into());
                    ui.label(egui::RichText::new(p).font(font(12.5)));
                    if widgets::secondary_button(ui, "변경…", &pal).clicked() {
                        self.settings_open = false;
                        self.choose_library(&ctx);
                    }
                });
                ui.add_space(12.0);

                #[cfg(feature = "license")]
                self.license_settings(ui);

                ui.label(egui::RichText::new("화면").font(bold(13.0)).color(pal.text2));
                ui.horizontal(|ui| {
                    let mut t = self.cfg.theme;
                    if widgets::segmented(
                        ui,
                        &mut t,
                        &[
                            (ThemePref::Cream, "크림"),
                            (ThemePref::Cocoa, "코코아"),
                            (ThemePref::System, "시스템"),
                            (ThemePref::Dark, "클래식 다크"),
                            (ThemePref::Light, "클래식 라이트"),
                        ],
                        &pal,
                    ) {
                        self.set_theme(&ctx, t);
                    }
                });
                ui.add_space(6.0);
                widgets::switch(ui, &mut self.cfg.square_tiles, "썸네일을 정사각형으로 자르기", &pal);
                widgets::switch(ui, &mut self.cfg.show_filmstrip, "사진 보기에서 필름 스트립 표시", &pal);
                ui.horizontal(|ui| {
                    widgets::switch(ui, &mut self.cfg.show_cull_guide, "초기화면에 셀렉 순서 가이드 표시", &pal);
                    ui.add_space(8.0);
                    if widgets::secondary_button(ui, "가이드 열기…", &pal).clicked() {
                        self.settings_open = false;
                        self.open_guide(0);
                    }
                });
                ui.add_space(12.0);

                ui.label(egui::RichText::new("셀렉 (별점)").font(bold(13.0)).color(pal.text2));
                widgets::switch(ui, &mut self.cfg.auto_advance, "별점을 매기면 다음 사진으로 이동", &pal);
                if widgets::switch(
                    ui,
                    &mut self.cfg.write_xmp,
                    "별점·태그를 XMP 사이드카(.xmp)에 기록 — Lightroom/Capture One 호환",
                    &pal,
                )
                .changed()
                {
                    self.xmp_enabled.store(self.cfg.write_xmp, std::sync::atomic::Ordering::Relaxed);
                }
                ui.add_space(12.0);

                self.cull_settings(ui);
                ui.add_space(12.0);

                ui.label(egui::RichText::new("가져오기").font(bold(13.0)).color(pal.text2));
                widgets::switch(ui, &mut self.cfg.auto_open_import, "SD 카드를 연결하면 가져오기 화면 열기", &pal);
                widgets::switch(ui, &mut self.cfg.eject_after_import, "가져오기가 끝나면 카드 추출", &pal);
                ui.add_space(12.0);

                ui.label(egui::RichText::new("데이터").font(bold(13.0)).color(pal.text2));
                ui.horizontal(|ui| {
                    if widgets::secondary_button(ui, "카탈로그 CSV로 내보내기…", &pal).clicked() {
                        self.export_csv();
                    }
                    if widgets::secondary_button(ui, "썸네일 모두 다시 만들기", &pal).clicked() {
                        if let Some(st) = &self.lib {
                            let ids: Vec<i64> =
                                st.index.assets.iter().filter(|a| !a.is_video()).map(|a| a.id).collect();
                            self.rebuild_thumbnails(&ctx, ids);
                            if let Some(t) = &mut self.thumbs {
                                t.clear();
                            }
                        }
                    }
                });
                ui.add_space(14.0);
                ui.label(egui::RichText::new("단축키").font(bold(13.0)).color(pal.text2));
                for (k, d) in [
                    ("F1–F5  /  1–5", "별점 1–5개"),
                    ("0  /  F6", "별점 지우기"),
                    ("P", "픽 — A컷 (다시 누르면 해제)"),
                    ("X", "거절 — B컷 (다시 누르면 해제)"),
                    ("U", "픽/거절 해제"),
                    ("⇧1 – ⇧9", "고른 사진을 작업 중인 작품의 1–9번째 테마로 보내기 / 빼기"),
                    ("Shift + 클릭", "여러 장 범위 선택 (라이브러리 · SD 카드 가져오기)"),
                    ("Space / Enter", "사진 크게 보기 / 돌아가기"),
                    ("Space 두 번", "사진 한가운데 100% 확대 / 전체 보기"),
                    ("← → ↑ ↓", "이동 (Shift: 범위 선택)"),
                    ("Z", "100% 확대 (사진 보기) — 다음 사진에서도 유지"),
                    ("G", "구도 보기 — 3분할 · 헤드룸 · 시선 · 머리 뒤 선 · 수평"),
                    ("R", "크롭 · 수평 맞추기 (사진 보기)"),
                    ("⌘/Ctrl + 1·2·3·4", "연 · 월 · 일 · 모든 사진"),
                    ("⌘/Ctrl + I", "정보 패널"),
                    ("⌘/Ctrl + F", "검색"),
                    ("⌘/Ctrl + A", "모두 선택 (라이브러리 · SD 카드 가져오기)"),
                    ("⌘/Ctrl + + / −", "썸네일 크기"),
                ] {
                    ui.horizontal(|ui| {
                        ui.add_sized(vec2(150.0, 18.0), egui::Label::new(egui::RichText::new(k).font(bold(12.0))));
                        ui.label(egui::RichText::new(d).font(font(12.0)).color(pal.text2));
                    });
                }
            });
            ui.add_space(14.0);
            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                if widgets::primary_button(ui, "완료", &pal, true).clicked() {
                    self.settings_open = false;
                }
            });
        });
        if resp.should_close() {
            self.settings_open = false;
        }
        if !self.settings_open {
            self.cfg.save();
        }
    }

    fn cull_settings(&mut self, ui: &mut Ui) {
        let pal = self.pal;
        let ctx = ui.ctx().clone();
        ui.label(egui::RichText::new("셀렉 도우미 (B컷 찾기)").font(bold(13.0)).color(pal.text2));
        ui.label(
            egui::RichText::new(
                "초점·흔들림·눈 감음·노출·연사와 구도(3분할·헤드룸·시선 앞 공간·머리 뒤 선·수평)를 분석해 B컷 \
                 후보를 표시하고, 내가 고른 픽(P)·거절(X)·별점에서 장면(인물/풍경/정물…)별 기준과 내가 즐겨 쓰는 \
                 구도를 학습합니다. 사진은 절대 지우지 않습니다.",
            )
            .font(font(11.5))
            .color(pal.text3),
        );
        ui.add_space(4.0);
        if widgets::switch(ui, &mut self.cfg.cull_auto, "새로 가져온 사진을 자동으로 분석", &pal).changed()
            && self.cfg.cull_auto
        {
            self.ensure_analysis(&ctx);
        }
        widgets::switch(ui, &mut self.cfg.cull_badges, "썸네일에 B컷 후보 · 픽 · 거절 · 연사 순위 표시", &pal);
        ui.horizontal(|ui| {
            ui.label(egui::RichText::new("B컷 후보 기준").font(font(12.5)));
            let mut t = self.cfg.cull_threshold as f32;
            ui.spacing_mut().slider_width = 180.0;
            if ui
                .add(egui::Slider::new(&mut t, 30.0..=90.0).step_by(5.0).fixed_decimals(0).suffix("%"))
                .on_hover_text("낮추면 더 많이 걸러내고(놓치는 B컷 감소), 높이면 확실한 것만 표시합니다")
                .changed()
            {
                self.set_cull_threshold(t as u8);
            }
        });
        ui.add_space(4.0);
        ui.label(egui::RichText::new("학습에 쓰는 내 셀렉").font(font(12.5)));
        let before = self.cfg.learn;
        widgets::switch(ui, &mut self.cfg.learn.one_star_is_b, "★1개는 B컷으로 학습", &pal);
        ui.horizontal(|ui| {
            ui.label(egui::RichText::new("A컷으로 학습할 별점").font(font(12.0)).color(pal.text2));
            let mut v = self.cfg.learn.a_min_rating;
            if widgets::segmented(ui, &mut v, &[(2, "★2+"), (3, "★3+"), (4, "★4+"), (0, "픽만")], &pal) {
                self.cfg.learn.a_min_rating = v;
            }
        });
        ui.label(
            egui::RichText::new("픽(P)은 항상 A컷, 거절(X)은 항상 B컷으로 학습합니다.")
                .font(font(11.0))
                .color(pal.text3),
        );
        // Which rules count: a rule turned off is not measured as far as the models know, is never
        // a reason, and is not learned either.
        ui.add_space(6.0);
        ui.label(egui::RichText::new("B컷으로 볼 기준").font(font(12.5)));
        ui.label(
            egui::RichText::new(
                "끈 기준은 B컷 판단 · 학습 · 근거 표시에서 모두 빠집니다. 예: 가운데 구도를 즐겨 쓴다면 3분할을 끄세요.",
            )
            .font(font(11.0))
            .color(pal.text3),
        );
        use photoorg_core::cull::learn::reason as r;
        let groups: [(&str, &[(u32, &str)]); 3] = [
            (
                "초점 · 노출",
                &[
                    (r::BLUR, "초점 흐림"),
                    (r::SHAKE, "흔들림"),
                    (r::FACE_BLUR, "얼굴 초점 빗나감"),
                    (r::FOCUS_BG, "초점이 배경에"),
                    (r::EYES, "눈 감음"),
                    (r::OVER, "노출 과다"),
                    (r::UNDER, "노출 부족"),
                    (r::NOISE, "고감도 노이즈"),
                    (r::BURST, "연사 중 덜 선명"),
                ],
            ),
            (
                "구도 · 프레이밍",
                &[
                    (r::THIRDS, "3분할"),
                    (r::HEADROOM, "헤드룸 (머리 위 여백)"),
                    (r::LEAD_ROOM, "시선 앞 공간"),
                    (r::MERGER, "머리 뒤 기둥 · 가로선"),
                    (r::TILT, "수평 · 수직 기울어짐"),
                    (r::CUT, "얼굴이 프레임에 잘림"),
                ],
            ),
            ("내 취향", &[(r::MY_COMPOSITION, "내가 자주 쓰는 구도와 다름"), (r::TASTE, "내가 거절한 사진과 비슷")]),
        ];
        for (title, rules) in groups {
            ui.label(egui::RichText::new(title).font(font(11.5)).color(pal.text2));
            egui::Grid::new(("b-rules", title)).num_columns(2).spacing(vec2(18.0, 2.0)).show(ui, |ui| {
                for (k, (bit, label)) in rules.iter().enumerate() {
                    let mut on = self.cfg.learn.off & bit == 0;
                    if widgets::switch(ui, &mut on, label, &pal).changed() {
                        if on {
                            self.cfg.learn.off &= !bit;
                        } else {
                            self.cfg.learn.off |= bit;
                        }
                    }
                    if k % 2 == 1 {
                        ui.end_row();
                    }
                }
            });
        }
        if self.cfg.learn != before {
            self.labels_dirty_at = Some(ctx.input(|i| i.time) - 10.0);
        }
        // Learning status per scene.
        ui.add_space(6.0);
        if let Some(rep) = &self.cull_report {
            let analysed = self.lib.as_ref().map(|s| s.analysed).unwrap_or(0);
            ui.label(
                egui::RichText::new(format!("분석된 사진 {}장 · 학습 현황", format::count(analysed))).font(bold(12.0)),
            );
            egui::Grid::new("learn-report").num_columns(5).spacing(vec2(14.0, 3.0)).striped(true).show(ui, |ui| {
                for h in ["장면", "A컷", "B컷", "기준", "구분 정확도"] {
                    ui.label(egui::RichText::new(h).font(font(11.0)).color(pal.text3));
                }
                ui.end_row();
                for s in &rep.scenes {
                    let name = s.scene.map(|x| x.label()).unwrap_or("전체");
                    ui.label(egui::RichText::new(name).font(if s.scene.is_none() { bold(11.5) } else { font(11.5) }));
                    ui.label(egui::RichText::new(s.a.to_string()).font(font(11.5)));
                    ui.label(egui::RichText::new(s.b.to_string()).font(font(11.5)));
                    let c = match s.model {
                        "장면별 학습" => pal.success,
                        "전체 학습" => pal.accent,
                        _ => pal.text2,
                    };
                    ui.label(egui::RichText::new(s.model).font(font(11.5)).color(c));
                    // From the last "내 셀렉 정확도" measurement (photos not learned from).
                    let acc = self.accuracy.latest().and_then(|m| match s.scene {
                        None => m.report.learned.auc,
                        Some(sc) => m.report.scenes.iter().find(|x| x.scene == sc).and_then(|x| x.learned_auc),
                    });
                    ui.label(
                        egui::RichText::new(acc.map(|a| format!("{:.0}%", a * 100.0)).unwrap_or("–".into()))
                            .font(font(11.5)),
                    );
                    ui.end_row();
                }
            });
            ui.label(
                egui::RichText::new(
                    "A·B컷이 각각 6장 이상이면 내 기준으로, 한 장면에서 각각 10장 이상이면 그 장면만의 기준으로 학습합니다.",
                )
                .font(font(11.0))
                .color(pal.text3),
            );
        } else if self.analysis_job.is_some() {
            ui.label(egui::RichText::new("분석 중…").font(font(11.5)).color(pal.text3));
        }
        ui.add_space(4.0);
        ui.horizontal(|ui| {
            if widgets::secondary_button(ui, "지금 다시 학습", &pal).clicked() {
                self.start_rescore(&ctx, false);
            }
            let label = match self.accuracy.headline() {
                Some(p) => format!("내 셀렉 정확도 {p:.0}%…"),
                None => "내 셀렉 정확도…".to_string(),
            };
            if widgets::secondary_button(ui, &label, &pal).clicked() {
                self.accuracy.open = true;
            }
            if widgets::secondary_button(ui, "모든 사진 다시 분석", &pal).clicked() {
                self.reanalyse_all(&ctx);
            }
            if self.analysis_job.is_some() && widgets::secondary_button(ui, "분석 중지", &pal).clicked() {
                self.cancel_analysis();
            }
        });
    }

    pub fn export_csv(&mut self) {
        let Some(st) = &self.lib else { return };
        let Some(path) = rfd::FileDialog::new()
            .set_title("카탈로그 내보내기")
            .set_file_name(format!("{}-catalog.csv", st.lib.name()))
            .add_filter("CSV", &["csv"])
            .save_file()
        else {
            return;
        };
        let res = (|| -> anyhow::Result<usize> {
            use std::io::Write;
            let mut f = std::fs::File::create(&path)?;
            f.write_all("\u{feff}".as_bytes())?;
            st.catalog.export_csv(std::io::BufWriter::new(f))
        })();
        match res {
            Ok(n) => self.toast(format!("{}개 항목을 내보냈습니다: {}", format::count(n), path.display()), false),
            Err(e) => self.toast(format!("내보내기 실패: {e:#}"), true),
        }
    }

    /// Show a file in the OS file manager.
    pub fn reveal(&mut self, path: &std::path::Path) {
        let res = if cfg!(target_os = "macos") {
            std::process::Command::new("open").arg("-R").arg(path).spawn().map(|_| ())
        } else if cfg!(target_os = "windows") {
            std::process::Command::new("explorer").arg(format!("/select,{}", path.display())).spawn().map(|_| ())
        } else {
            let dir = path.parent().unwrap_or(path);
            std::process::Command::new("xdg-open").arg(dir).spawn().map(|_| ())
        };
        if let Err(e) = res {
            self.toast(format!("파일 위치를 열 수 없습니다: {e}"), true);
        }
    }

    /// Example destination path for the import options.
    pub fn example_destination(&self) -> String {
        let o = &self.cfg.import;
        let mut m = photoorg_core::Metadata {
            make: Some("Canon".into()),
            model: Some("Canon EOS R5".into()),
            captured_at: Some(chrono::Local::now().naive_local()),
            ..Default::default()
        };
        let mut stem = "IMG_0001".to_string();
        if let Some(sess) = &self.import {
            if let Some(g) = sess.scan.as_ref().and_then(|s| {
                s.groups.iter().find(|g| g.has_included_files(o) && !g.is_imported_for(o) && !g.is_video())
            }) {
                m = g.meta.clone();
                stem = g.stem.clone();
            }
        }
        let dir = template::render(&o.folder_template, &m, None, &stem);
        let name = template::render(&o.file_template, &m, None, &stem);
        let root = self.lib.as_ref().map(|l| l.lib.name()).unwrap_or_default();
        if o.jpeg_only {
            return format!("{root}/{dir}/{name}.JPG");
        }
        let raw =
            if o.raw_subfolder.trim().is_empty() { String::new() } else { format!("{}/", o.raw_subfolder.trim()) };
        format!("{root}/{dir}/{name}.JPG   ·   {root}/{dir}/{raw}{name}.RAW")
    }
}

/// "…/외장하드/Photos" style shortening for long paths.
pub fn short_path(p: &std::path::Path) -> String {
    let comps: Vec<String> = p.components().map(|c| c.as_os_str().to_string_lossy().into_owned()).collect();
    if comps.len() <= 4 {
        return p.display().to_string();
    }
    format!("…/{}", comps[comps.len() - 3..].join("/"))
}
