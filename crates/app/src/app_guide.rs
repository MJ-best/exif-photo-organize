//! 4-step photo culling workflow tutorial guide:
//! 1. Reject B-cuts (`X`) -> 2. Pick usable photos (`P`) -> 3. Rate picked photos (`F1–F5` / `1–5`)
//!    -> 4. Create an album / project (작품) and organise (`⇧1–9`).

use crate::app::{LibState, PhotoApp, SideSel};
use crate::app_projects::ProjectDialog;
use crate::theme::{bold, font, Palette};
use crate::widgets::{self, Icon};
use eframe::egui::{self, pos2, vec2, Align2, Color32, Frame, Margin, Rect, Sense, Stroke, StrokeKind, Ui, UiBuilder};
use photoorg_core::format;

pub struct GuideStep {
    pub num: &'static str,
    pub short_title: &'static str,
    pub medium_title: &'static str,
    pub compact_title: &'static str,
    pub key_badge: &'static str,
    pub card_desc: &'static str,
    pub title: &'static str,
    pub summary: &'static str,
    pub why: &'static str,
    pub bullets: &'static [&'static str],
    pub shortcuts: &'static [(&'static str, &'static str)],
    pub icon: Icon,
}

pub const GUIDE_STEPS: [GuideStep; 4] = [
    GuideStep {
        num: "1",
        short_title: "B컷 쳐내기",
        medium_title: "B컷 쳐내기",
        compact_title: "B컷",
        key_badge: "X",
        card_desc: "흔들림 · 눈 감음 · 초점 나감 거절",
        title: "B컷 쳐내기",
        summary: "흐리거나 눈을 감은 실패 컷을 먼저 걸러냅니다.",
        why: "실패한 사진을 먼저 덜어내면 남은 사진에 집중하기 쉽고, 셀렉 도우미도 내 B컷 기준을 빠르게 학습합니다.",
        bullets: &[
            "사이드바 「셀렉 도우미 → B컷 후보」 또는 「아직 고르지 않은 사진」에서 시작하세요.",
            "초점이 나갔거나 흔들린 사진, 눈을 감은 사진은 X 키로 거절합니다. 실수했다면 U 로 해제할 수 있어요.",
            "Space 로 크게 보고, Space 두 번(또는 Z)으로 100% 확대한 채 ← → 로 넘기면 연사의 초점을 바로 비교할 수 있습니다.",
            "거절은 표시일 뿐 원본은 지워지지 않아요. 셀렉이 끝나면 「거절 (B컷)」에서 한 번에 휴지통으로 비울 수 있습니다.",
        ],
        shortcuts: &[
            ("X", "거절 — B컷 (다시 누르면 해제)"),
            ("U", "픽 / 거절 표시 해제"),
            ("Space ×2 / Z", "100% 초점 확대 (다음 사진에도 유지)"),
            ("← →", "이전 · 다음 사진 이동"),
        ],
        icon: Icon::Reject,
    },
    GuideStep {
        num: "2",
        short_title: "쓸 수 있는 사진 픽",
        medium_title: "사진 픽",
        compact_title: "픽",
        key_badge: "P",
        card_desc: "남은 사진 중 쓸 만한 컷 고르기",
        title: "쓸 수 있는 사진 픽",
        summary: "B컷을 빼고 남은 사진 중 쓸 만한 컷을 골라 모읍니다.",
        why: "쓸 수 있는 사진만 먼저 픽(P)으로 추려 두면, 다음 단계에서 별점을 매길 대상이 한눈에 정리됩니다.",
        bullets: &[
            "「아직 고르지 않은 사진」이나 「셀렉 도우미 → A컷 후보」를 보며 살리고 싶은 사진에 P 키를 누르세요.",
            "그리드에서 Shift+클릭 또는 ⌘/Ctrl+클릭으로 여러 장을 한꺼번에 고른 뒤 P 를 누를 수도 있습니다.",
            "픽(P)과 거절(X)이 쌓일수록 셀렉 도우미가 내 취향과 즐겨 쓰는 구도까지 장면별로 학습합니다.",
        ],
        shortcuts: &[
            ("P", "픽 — A컷 (다시 누르면 해제)"),
            ("U", "픽 / 거절 표시 해제"),
            ("Shift + 클릭", "여러 장 범위 선택"),
            ("G", "구도 가이드 보기 (크게 보기에서)"),
        ],
        icon: Icon::Flag,
    },
    GuideStep {
        num: "3",
        short_title: "픽한 사진 별점 주기",
        medium_title: "별점 주기",
        compact_title: "별점",
        key_badge: "1~5",
        card_desc: "픽한 사진에 ★1~5로 순위 매기기",
        title: "픽한 사진 별점 주기",
        summary: "픽해 둔 사진에 별점을 매겨 베스트 컷을 가립니다.",
        why: "이미 쓸 만한 사진만 모아 둔 상태라, 완성도와 용도에 따라 ★1~★5로 나누기가 훨씬 빠르고 정확합니다.",
        bullets: &[
            "사이드바 「픽 (A컷)」을 열고, F1~F5 또는 숫자 1~5 키로 별점을 매기세요. (0 · F6 으로 해제)",
            "설정에서 ‘별점을 매기면 다음 사진으로 이동’을 켜면 키 한 번에 다음 컷으로 넘어가 속도가 빨라집니다.",
            "크게 보기에서 R 키를 누르면 원본을 건드리지 않고 자동 수평 · 구도 크롭까지 바로 맞출 수 있어요.",
            "매긴 별점은 .xmp 사이드카에도 기록되어 Lightroom · Capture One 에서 그대로 이어집니다.",
        ],
        shortcuts: &[
            ("F1~F5 / 1~5", "별점 1~5개 매기기"),
            ("0 / F6", "별점 지우기"),
            ("R", "크롭 · 자동 수평 맞추기"),
            ("⌘/Ctrl + I", "정보 패널 · 촬영값 보기"),
        ],
        icon: Icon::Star,
    },
    GuideStep {
        num: "4",
        short_title: "앨범(작품) 정리",
        medium_title: "앨범(작품)",
        compact_title: "앨범",
        key_badge: "⇧1~9",
        card_desc: "작품 · 테마로 분류해 폴더째 정리",
        title: "앨범(작품) 만들어 넣고 정리",
        summary: "별점 준 사진을 앨범(작품) · 테마에 넣어 마무리합니다.",
        why: "사진집 · 전시 · 여행처럼 주제별 앨범(작품)을 만들어 두면, 폴더째 Lightroom 으로 넘기거나 테마별로 바로 내보낼 수 있어요.",
        bullets: &[
            "사이드바 「작품 → 새 작품…」에서 앨범(작품) 이름과 테마를 만드세요. (예: 바다 사진집 → 새벽 · 파도 · 빛)",
            "「별점 있는 사진」이나 「픽 (A컷)」을 열면 사진 위에 ‘테마로 보내기’ 바가 나타납니다.",
            "사진을 고르고 위쪽 테마 버튼이나 ⇧1~⇧9 단축키로 원하는 테마에 넣으세요. (한 사진에 여러 테마도 가능)",
            "정리가 끝나면 작품 화면의 「작품 폴더로 모으기…」로 RAW · JPEG · XMP 를 한 폴더에 모아 편집하거나 내보냅니다.",
        ],
        shortcuts: &[
            ("⇧1 ~ ⇧9", "작업 중인 작품의 1~9번 테마로 보내기 / 빼기"),
            ("작품 폴더 모으기", "RAW · JPEG · XMP 를 한 폴더로 정리"),
            ("테마별 내보내기", "원본 · JPEG만 · 작게 · ZIP 묶기"),
        ],
        icon: Icon::Album,
    },
];

/// Snapshot of library culling progress across the 4 workflow steps.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct GuideProgress {
    pub total: usize,
    pub candidates: usize,
    pub rejected: usize,
    pub picked: usize,
    pub open: usize,
    pub keepers: usize,
    pub rated: usize,
    pub projects: usize,
    pub in_projects: usize,
}

impl GuideProgress {
    pub fn from_lib(lib: Option<&LibState>) -> Self {
        let Some(st) = lib else { return Self::default() };
        Self {
            total: st.totals.total,
            candidates: st.cull_counts[0],
            rejected: st.cull_counts[1],
            picked: st.cull_counts[2],
            open: st.open_count,
            keepers: st.cull_counts[5],
            rated: st.totals.ratings[1..].iter().sum(),
            projects: st.index.projects.len(),
            in_projects: st.project_counts.values().sum(),
        }
    }

    /// Which step (0..4) is the natural next step for this library.
    pub fn suggested_step(&self) -> usize {
        if self.total == 0 {
            return 0;
        }
        if self.rejected == 0 && self.picked == 0 && self.rated == 0 {
            return 0;
        }
        if self.rejected == 0 && self.candidates > 0 {
            return 0;
        }
        if self.picked == 0 && self.open > 0 {
            return 1;
        }
        if self.picked > 0 && self.rated == 0 {
            return 2;
        }
        if (self.rated > 0 || self.picked > 0) && (self.projects == 0 || self.in_projects == 0) {
            return 3;
        }
        0
    }

    pub fn step_done(&self, step: usize) -> bool {
        match step {
            0 => self.rejected > 0,
            1 => self.picked > 0,
            2 => self.rated > 0,
            3 => self.in_projects > 0,
            _ => false,
        }
    }

    pub fn step_status(&self, step: usize) -> Option<String> {
        if self.total == 0 {
            return None;
        }
        match step {
            0 if self.rejected > 0 => Some(format!("거절 {}장", format::count(self.rejected))),
            0 if self.candidates > 0 => Some(format!("후보 {}장", format::count(self.candidates))),
            1 if self.picked > 0 => Some(format!("픽 {}장", format::count(self.picked))),
            1 if self.open > 0 => Some(format!("미결정 {}장", format::count(self.open))),
            2 if self.rated > 0 => Some(format!("별점 {}장", format::count(self.rated))),
            2 if self.picked > 0 => Some(format!("픽 {}장 대기", format::count(self.picked))),
            3 if self.in_projects > 0 => Some(format!("정리 {}장", format::count(self.in_projects))),
            3 if self.projects > 0 => Some(format!("작품 {}개", format::count(self.projects))),
            _ => None,
        }
    }
}

fn step_color(step: usize, pal: &Palette) -> Color32 {
    match step {
        0 => pal.danger,
        1 => pal.success,
        2 => pal.star,
        _ => pal.accent,
    }
}

/// Draw a small keycap badge (e.g. `X`, `P`, `1~5`, `⇧1~9`) and return its rect.
fn paint_keycap(
    p: &egui::Painter,
    right_center: egui::Pos2,
    text: &str,
    pal: &Palette,
    highlight: Option<Color32>,
) -> Rect {
    let fg = highlight.unwrap_or(pal.text);
    let bg = highlight.map_or(pal.control_bg, |c| c.gamma_multiply(0.16));
    let stroke = highlight.map_or(pal.separator, |c| c.gamma_multiply(0.55));
    let g = p.layout_no_wrap(text.to_owned(), bold(10.5), fg);
    let sz = vec2((g.size().x + 12.0).max(22.0), 18.0);
    let rect = Align2::RIGHT_CENTER.anchor_size(right_center, sz);
    p.rect(rect, 5.0, bg, Stroke::new(1.0, stroke), StrokeKind::Inside);
    p.galley(rect.center() - g.size() / 2.0, g, fg);
    rect
}

impl PhotoApp {
    pub fn open_guide(&mut self, step: usize) {
        self.guide_step = step.min(GUIDE_STEPS.len() - 1);
        self.guide_open = true;
    }

    /// Compact 4-step culling workflow strip above the initial library grid (`SideSel::All`).
    /// Never overlaps photos, and adapts smoothly from 960px (even with info panel open) to 1600px+.
    pub fn cull_guide_bar(&mut self, ui: &mut Ui) {
        let pal = self.pal;
        let prog = GuideProgress::from_lib(self.lib.as_ref());
        let suggested = prog.suggested_step();

        let (rect, _) = ui.allocate_exact_size(vec2(ui.available_width(), 44.0), Sense::hover());
        ui.painter().rect_filled(rect, 0.0, pal.accent.gamma_multiply(0.07));
        widgets::separator_h(ui, rect, &pal);

        // Right controls first: "자세히" (or "?" when narrow) + dismiss "×".
        let right_w = if rect.width() < 520.0 { 66.0 } else { 96.0 };
        let right = Rect::from_min_max(
            pos2(rect.right() - 12.0 - right_w, rect.top()),
            pos2(rect.right() - 12.0, rect.bottom()),
        );
        let mut rui =
            ui.new_child(UiBuilder::new().max_rect(right).layout(egui::Layout::right_to_left(egui::Align::Center)));
        rui.spacing_mut().item_spacing.x = 4.0;
        let mut open_step: Option<usize> = None;
        let mut dismiss = false;
        let (xr, xresp) = rui.allocate_exact_size(vec2(24.0, 24.0), Sense::click());
        if xresp.hovered() {
            rui.painter().rect_filled(xr, 6.0, pal.hover);
        }
        widgets::paint_icon(
            rui.painter(),
            xr.shrink(6.0),
            Icon::Close,
            if xresp.hovered() { pal.text } else { pal.text2 },
        );
        if xresp.on_hover_text("초기화면 안내 숨기기 (왼쪽 아래 '?' 버튼에서 언제든 다시 열 수 있어요)").clicked()
        {
            dismiss = true;
        }
        let detail_label = if rect.width() < 520.0 { "?" } else { "가이드" };
        let dr = rui
            .add(egui::Button::new(egui::RichText::new(detail_label).font(bold(11.5)).color(pal.accent)).frame(false))
            .on_hover_text("4단계 사진 셀렉 순서 가이드 자세히 보기");
        if dr.clicked() {
            open_step = Some(suggested);
        }
        let right_left = rui.min_rect().left();

        // Left: 4 clickable step pills in remaining width.
        let left =
            Rect::from_min_max(pos2(rect.left() + 14.0, rect.top() + 5.0), pos2(right_left - 8.0, rect.bottom() - 5.0));
        let avail_w = left.width();
        let show_prefix = avail_w >= 620.0;
        let tier = if avail_w >= 820.0 {
            3
        } else if avail_w >= 540.0 {
            2
        } else if avail_w >= 400.0 {
            1
        } else {
            0
        };

        let mut lui =
            ui.new_child(UiBuilder::new().max_rect(left).layout(egui::Layout::left_to_right(egui::Align::Center)));
        lui.set_clip_rect(left.expand2(vec2(0.0, 5.0)));
        lui.spacing_mut().item_spacing.x = if tier == 0 { 3.0 } else { 5.0 };

        if show_prefix {
            lui.label(egui::RichText::new("셀렉 순서").font(bold(11.5)).color(pal.text2));
            lui.add_space(2.0);
        }

        for (i, step) in GUIDE_STEPS.iter().enumerate() {
            if i > 0 {
                lui.label(egui::RichText::new("›").font(bold(12.0)).color(pal.text3));
            }
            let text = match tier {
                3 => format!("{} ({})", step.short_title, step.key_badge),
                2 => format!("{} ({})", step.medium_title, step.key_badge),
                1 => format!("{} ({})", step.compact_title, step.key_badge),
                _ => step.compact_title.to_string(),
            };
            let done = prog.step_done(i);
            let active = i == suggested;
            let tint = step_color(i, &pal);
            let font_sz = if tier == 0 { 11.0 } else { 11.5 };
            let g = lui.painter().layout_no_wrap(
                text.clone(),
                if active { bold(font_sz) } else { font(font_sz) },
                pal.text,
            );
            let num_w = 16.0;
            let pad_x = if tier == 0 { 6.0 } else { 8.0 };
            let pill_w = pad_x + num_w + 4.0 + g.size().x + pad_x;
            let (pr, presp) = lui.allocate_exact_size(vec2(pill_w, 26.0), Sense::click());
            let p = lui.painter();
            let (bg, stroke) = if active {
                (pal.control_sel, Stroke::new(1.2, pal.accent))
            } else if presp.hovered() {
                (pal.control_sel, Stroke::new(1.0, pal.separator))
            } else {
                (pal.panel_bg, Stroke::new(1.0, pal.separator.gamma_multiply(0.85)))
            };
            p.rect(pr, 13.0, bg, stroke, StrokeKind::Inside);
            let nc = pos2(pr.left() + pad_x + num_w / 2.0, pr.center().y);
            let badge_col = if done {
                pal.success
            } else if active {
                tint
            } else {
                pal.text3
            };
            p.circle_filled(nc, 7.5, badge_col);
            if done {
                widgets::paint_icon(p, Rect::from_center_size(nc, vec2(9.0, 9.0)), Icon::Check, Color32::WHITE);
            } else {
                p.text(nc, Align2::CENTER_CENTER, step.num, bold(9.5), Color32::WHITE);
            }
            p.galley(pos2(pr.left() + pad_x + num_w + 4.0, pr.center().y - g.size().y / 2.0), g, pal.text);
            let status_line = prog.step_status(i).map(|s| format!("\n현재: {s}")).unwrap_or_default();
            let tip = format!(
                "{}단계 · {} ({})\n{}{}\n클릭하면 자세한 안내와 바로가기를 엽니다",
                step.num, step.title, step.key_badge, step.summary, status_line
            );
            if presp.on_hover_text(tip).clicked() {
                open_step = Some(i);
            }
        }

        if let Some(step) = open_step {
            self.open_guide(step);
        }
        if dismiss {
            self.cfg.show_cull_guide = false;
            self.cfg.save();
            self.toast("셀렉 순서 가이드를 숨겼습니다. 왼쪽 아래 '?' 버튼에서 언제든 다시 열 수 있어요.", false);
        }
    }

    /// 4-step visual workflow cards for the Welcome screen and empty-library initial screen.
    /// Uses a horizontal 4-column row with arrows when wide, or a 2×2 grid when narrow.
    pub fn guide_flow_cards(&mut self, ui: &mut Ui, width: f32, compact: bool) {
        let pal = self.pal;
        let horizontal = width >= 540.0;
        let card_h = if compact { 84.0 } else { 90.0 };
        let mut clicked: Option<usize> = None;

        // Section header row inside the flow container.
        let (hdr, _) = ui.allocate_exact_size(vec2(width, 22.0), Sense::hover());
        ui.painter().text(
            pos2(hdr.left() + 2.0, hdr.center().y),
            Align2::LEFT_CENTER,
            "사진 셀렉 순서 가이드",
            bold(12.5),
            pal.text,
        );
        let link_r = Rect::from_min_max(pos2(hdr.right() - 96.0, hdr.top()), hdr.max);
        let link_resp = ui.interact(link_r, ui.scope_id().with(("guide-detail-link", compact)), Sense::click());
        ui.painter().text(
            link_r.right_center(),
            Align2::RIGHT_CENTER,
            "자세히 보기 ›",
            font(11.5),
            if link_resp.hovered() { pal.text } else { pal.accent },
        );
        if link_resp.clicked() {
            clicked = Some(0);
        }

        ui.add_space(6.0);
        if horizontal {
            let arrow_w = 14.0;
            let card_w = ((width - arrow_w * 3.0) / 4.0).floor().max(110.0);
            let (row_rect, _) = ui.allocate_exact_size(vec2(width, card_h), Sense::hover());
            let mut x = row_rect.left();
            for (i, step) in GUIDE_STEPS.iter().enumerate() {
                if i > 0 {
                    ui.painter().text(
                        pos2(x + arrow_w / 2.0, row_rect.center().y),
                        Align2::CENTER_CENTER,
                        "›",
                        bold(15.0),
                        pal.text3,
                    );
                    x += arrow_w;
                }
                let r = Rect::from_min_size(pos2(x, row_rect.top()), vec2(card_w, card_h));
                if draw_step_card(ui, r, i, step, &pal, compact, ("flow-h", compact, i)).clicked() {
                    clicked = Some(i);
                }
                x += card_w;
            }
        } else {
            let gap = 8.0;
            let card_w = ((width - gap) / 2.0).floor().max(120.0);
            for row_idx in 0..2 {
                if row_idx > 0 {
                    ui.add_space(gap);
                }
                let (row_rect, _) = ui.allocate_exact_size(vec2(width, card_h), Sense::hover());
                for col_idx in 0..2 {
                    let i = row_idx * 2 + col_idx;
                    let step = &GUIDE_STEPS[i];
                    let r = Rect::from_min_size(
                        pos2(row_rect.left() + col_idx as f32 * (card_w + gap), row_rect.top()),
                        vec2(card_w, card_h),
                    );
                    if draw_step_card(ui, r, i, step, &pal, compact, ("flow-g", compact, i)).clicked() {
                        clicked = Some(i);
                    }
                }
            }
        }

        if let Some(step) = clicked {
            self.open_guide(step);
        }
    }

    /// Interactive 4-step culling tutorial modal dialog.
    pub fn guide_dialog_ui(&mut self, ui: &mut Ui) {
        let pal = self.pal;
        let ctx = ui.ctx().clone();
        let prog = GuideProgress::from_lib(self.lib.as_ref());

        // Left / Right arrow keys step through the 4 stages while the guide is open.
        if !ctx.egui_wants_keyboard_input() {
            let (prev, next) =
                ctx.input(|i| (i.key_pressed(egui::Key::ArrowLeft), i.key_pressed(egui::Key::ArrowRight)));
            if prev && self.guide_step > 0 {
                self.guide_step -= 1;
            } else if next && self.guide_step + 1 < GUIDE_STEPS.len() {
                self.guide_step += 1;
            }
        }

        let modal = egui::Modal::new(egui::Id::unique("cull-guide-modal")).frame(
            Frame::new()
                .fill(pal.panel_bg)
                .corner_radius(14.0)
                .inner_margin(Margin::same(22))
                .stroke(Stroke::new(1.0, pal.separator)),
        );
        let modal_w = 640.0_f32.min(ctx.content_rect().width() - 48.0).max(360.0);
        let max_body_h = (ctx.content_rect().height() - 180.0).max(260.0);

        let mut close = false;
        let mut jump: Option<GuideJump> = None;
        let mut show_bar = self.cfg.show_cull_guide;
        let active_idx = self.guide_step.min(GUIDE_STEPS.len() - 1);

        let resp = modal.show(&ctx, |ui| {
            ui.set_width(modal_w);

            // Header with mascot & title.
            ui.horizontal(|ui| {
                let (ir, _) = ui.allocate_exact_size(vec2(38.0, 38.0), Sense::hover());
                crate::icon::paint_mascot(&ctx, ui.painter(), ir);
                ui.add_space(4.0);
                ui.vertical(|ui| {
                    ui.label(egui::RichText::new("사진 셀렉 순서 튜토리얼 가이드").font(bold(18.0)));
                    ui.label(
                        egui::RichText::new("B컷 쳐내기 → 픽 → 별점 → 앨범(작품) 정리까지 4단계 흐름")
                            .font(font(12.0))
                            .color(pal.text2),
                    );
                });
            });
            ui.add_space(12.0);

            // Clickable 4-step flow stepper.
            let arrow_w = 14.0;
            let step_w = ((modal_w - arrow_w * 3.0) / 4.0).floor().max(80.0);
            let step_h = 62.0;
            let (srow, _) = ui.allocate_exact_size(vec2(modal_w, step_h), Sense::hover());
            let mut sx = srow.left();
            for (i, st) in GUIDE_STEPS.iter().enumerate() {
                if i > 0 {
                    ui.painter().text(
                        pos2(sx + arrow_w / 2.0, srow.center().y),
                        Align2::CENTER_CENTER,
                        "›",
                        bold(15.0),
                        pal.text3,
                    );
                    sx += arrow_w;
                }
                let r = Rect::from_min_size(pos2(sx, srow.top()), vec2(step_w, step_h));
                let sresp = ui.interact(r, ui.scope_id().with(("guide-step-tab", i)), Sense::click());
                let selected = i == active_idx;
                let done = prog.step_done(i);
                let tint = step_color(i, &pal);
                let p = ui.painter();
                let (bg, stroke) = if selected {
                    (pal.control_sel, Stroke::new(1.8, pal.accent))
                } else if sresp.hovered() {
                    (pal.control_sel, Stroke::new(1.0, pal.separator))
                } else {
                    (pal.content_bg, Stroke::new(1.0, pal.separator))
                };
                p.rect(r, 10.0, bg, stroke, StrokeKind::Inside);
                let bc = pos2(r.left() + 16.0, r.top() + 17.0);
                p.circle_filled(
                    bc,
                    8.5,
                    if done {
                        pal.success
                    } else if selected {
                        tint
                    } else {
                        pal.text3
                    },
                );
                if done {
                    widgets::paint_icon(p, Rect::from_center_size(bc, vec2(10.0, 10.0)), Icon::Check, Color32::WHITE);
                } else {
                    p.text(bc, Align2::CENTER_CENTER, st.num, bold(10.0), Color32::WHITE);
                }
                paint_keycap(p, pos2(r.right() - 8.0, r.top() + 17.0), st.key_badge, &pal, selected.then_some(tint));
                let title_w = (r.width() - 16.0).max(40.0);
                let mut tjob = egui::text::LayoutJob::simple_singleline(
                    st.medium_title.to_owned(),
                    if selected { bold(12.0) } else { font(12.0) },
                    pal.text,
                );
                tjob.wrap = egui::text::TextWrapping::truncate_at_width(title_w);
                let tg = p.layout_job(tjob);
                p.galley(pos2(r.left() + 9.0, r.top() + 30.0), tg, pal.text);

                let sub = prog.step_status(i).unwrap_or_else(|| format!("{}단계", st.num));
                let mut sjob = egui::text::LayoutJob::simple_singleline(sub, font(10.0), pal.text3);
                sjob.wrap = egui::text::TextWrapping::truncate_at_width(title_w);
                let sg = p.layout_job(sjob);
                p.galley(pos2(r.left() + 9.0, r.top() + 45.5), sg, pal.text3);

                if sresp.clicked() {
                    self.guide_step = i;
                }
                sx += step_w;
            }

            ui.add_space(12.0);

            // Active step detail card (scrollable if window is short).
            let step = &GUIDE_STEPS[self.guide_step];
            let tint = step_color(self.guide_step, &pal);
            egui::ScrollArea::vertical().id_salt("guide-body").max_height(max_body_h).auto_shrink([false, true]).show(
                ui,
                |ui| {
                    Frame::new()
                        .fill(pal.content_bg)
                        .corner_radius(12.0)
                        .inner_margin(Margin::same(16))
                        .stroke(Stroke::new(1.0, pal.separator))
                        .show(ui, |ui| {
                            ui.set_width((modal_w - 34.0).max(280.0));
                            ui.horizontal(|ui| {
                                let (ir, _) = ui.allocate_exact_size(vec2(28.0, 28.0), Sense::hover());
                                ui.painter().rect_filled(ir, 8.0, tint.gamma_multiply(0.16));
                                widgets::paint_icon(ui.painter(), ir.shrink(6.0), step.icon, tint);
                                ui.add_space(4.0);
                                ui.vertical(|ui| {
                                    ui.horizontal(|ui| {
                                        ui.label(
                                            egui::RichText::new(format!("{}단계 · {}", step.num, step.title))
                                                .font(bold(15.5)),
                                        );
                                        ui.add_space(4.0);
                                        let g =
                                            ui.painter().layout_no_wrap(step.key_badge.to_owned(), bold(11.0), tint);
                                        let (kr, _) = ui.allocate_exact_size(
                                            vec2((g.size().x + 14.0).max(26.0), 20.0),
                                            Sense::hover(),
                                        );
                                        ui.painter().rect(
                                            kr,
                                            5.0,
                                            tint.gamma_multiply(0.15),
                                            Stroke::new(1.0, tint.gamma_multiply(0.55)),
                                            StrokeKind::Inside,
                                        );
                                        ui.painter().galley(kr.center() - g.size() / 2.0, g, tint);
                                    });
                                    ui.label(egui::RichText::new(step.summary).font(font(12.5)).color(pal.text2));
                                });
                            });

                            ui.add_space(10.0);
                            Frame::new()
                                .fill(pal.panel_bg)
                                .corner_radius(8.0)
                                .inner_margin(Margin::symmetric(12, 8))
                                .show(ui, |ui| {
                                    ui.set_width(ui.available_width());
                                    ui.label(egui::RichText::new(step.why).font(font(12.0)).color(pal.text));
                                });

                            ui.add_space(10.0);
                            for (bi, line) in step.bullets.iter().enumerate() {
                                ui.horizontal_top(|ui| {
                                    ui.label(
                                        egui::RichText::new(format!("{}.", bi + 1)).font(bold(12.0)).color(pal.accent),
                                    );
                                    ui.label(egui::RichText::new(*line).font(font(12.5)).color(pal.text));
                                });
                                ui.add_space(2.0);
                            }

                            ui.add_space(10.0);
                            ui.label(egui::RichText::new("이 단계에서 자주 쓰는 키").font(bold(11.5)).color(pal.text2));
                            ui.add_space(4.0);
                            egui::Grid::new(("guide-keys", self.guide_step))
                                .num_columns(2)
                                .spacing(vec2(14.0, 4.0))
                                .show(ui, |ui| {
                                    for (k, desc) in step.shortcuts {
                                        let g = ui.painter().layout_no_wrap((*k).to_owned(), bold(11.0), pal.text);
                                        let (kr, _) = ui.allocate_exact_size(
                                            vec2((g.size().x + 14.0).max(76.0), 20.0),
                                            Sense::hover(),
                                        );
                                        ui.painter().rect(
                                            kr,
                                            5.0,
                                            pal.control_bg,
                                            Stroke::new(1.0, pal.separator),
                                            StrokeKind::Inside,
                                        );
                                        ui.painter().galley(kr.center() - g.size() / 2.0, g, pal.text);
                                        ui.label(egui::RichText::new(*desc).font(font(12.0)).color(pal.text2));
                                        ui.end_row();
                                    }
                                });

                            // Direct jump actions when a library is loaded.
                            if self.lib.is_some() {
                                ui.add_space(12.0);
                                ui.horizontal_wrapped(|ui| {
                                    ui.spacing_mut().item_spacing = vec2(8.0, 6.0);
                                    match self.guide_step {
                                        0 => {
                                            if prog.candidates > 0 {
                                                let lbl = format!("B컷 후보 열기 ({})", format::count(prog.candidates));
                                                if widgets::primary_button(ui, &lbl, &pal, true).clicked() {
                                                    jump = Some(GuideJump::Side(SideSel::Candidates));
                                                }
                                            }
                                            if prog.open > 0 {
                                                let lbl =
                                                    format!("아직 고르지 않은 사진 ({})", format::count(prog.open));
                                                let clicked = if prog.candidates == 0 {
                                                    widgets::primary_button(ui, &lbl, &pal, true).clicked()
                                                } else {
                                                    widgets::secondary_button(ui, &lbl, &pal).clicked()
                                                };
                                                if clicked {
                                                    jump = Some(GuideJump::Side(SideSel::Unrated));
                                                }
                                            }
                                            if prog.rejected > 0 {
                                                let lbl = format!("거절 (B컷) 보기 ({})", format::count(prog.rejected));
                                                if widgets::secondary_button(ui, &lbl, &pal).clicked() {
                                                    jump = Some(GuideJump::Side(SideSel::Rejected));
                                                }
                                            }
                                            if prog.total == 0
                                                && widgets::primary_button(ui, "폴더에서 가져오기…", &pal, true)
                                                    .clicked()
                                            {
                                                jump = Some(GuideJump::PickImport);
                                            }
                                        }
                                        1 => {
                                            if prog.open > 0 {
                                                let lbl =
                                                    format!("아직 고르지 않은 사진 ({})", format::count(prog.open));
                                                if widgets::primary_button(ui, &lbl, &pal, true).clicked() {
                                                    jump = Some(GuideJump::Side(SideSel::Unrated));
                                                }
                                            }
                                            if prog.keepers > 0 {
                                                let lbl = format!("A컷 후보 열기 ({})", format::count(prog.keepers));
                                                let clicked = if prog.open == 0 {
                                                    widgets::primary_button(ui, &lbl, &pal, true).clicked()
                                                } else {
                                                    widgets::secondary_button(ui, &lbl, &pal).clicked()
                                                };
                                                if clicked {
                                                    jump = Some(GuideJump::Side(SideSel::Keepers));
                                                }
                                            }
                                            if prog.picked > 0 {
                                                let lbl = format!("픽 (A컷) 보기 ({})", format::count(prog.picked));
                                                if widgets::secondary_button(ui, &lbl, &pal).clicked() {
                                                    jump = Some(GuideJump::Side(SideSel::Picked));
                                                }
                                            }
                                        }
                                        2 => {
                                            let pick_lbl = if prog.picked > 0 {
                                                format!("픽 (A컷) 열기 ({})", format::count(prog.picked))
                                            } else {
                                                "픽 (A컷) 열기".to_string()
                                            };
                                            if widgets::primary_button(ui, &pick_lbl, &pal, true).clicked() {
                                                jump = Some(GuideJump::Side(SideSel::Picked));
                                            }
                                            if prog.rated > 0 {
                                                let lbl = format!("별점 있는 사진 ({})", format::count(prog.rated));
                                                if widgets::secondary_button(ui, &lbl, &pal).clicked() {
                                                    jump = Some(GuideJump::Side(SideSel::Rated));
                                                }
                                            }
                                        }
                                        _ => {
                                            if prog.projects == 0 {
                                                if widgets::primary_button(ui, "새 작품(앨범) 만들기…", &pal, true)
                                                    .clicked()
                                                {
                                                    jump = Some(GuideJump::NewProject);
                                                }
                                            } else {
                                                let target_side =
                                                    if prog.rated > 0 { SideSel::Rated } else { SideSel::Picked };
                                                let lbl = if prog.rated > 0 {
                                                    format!(
                                                        "별점 있는 사진에서 테마로 보내기 ({})",
                                                        format::count(prog.rated)
                                                    )
                                                } else {
                                                    "픽 (A컷)에서 테마로 보내기".to_string()
                                                };
                                                if widgets::primary_button(ui, &lbl, &pal, true).clicked() {
                                                    jump = Some(GuideJump::Side(target_side));
                                                }
                                                if let Some(pid) = self.active_project {
                                                    if widgets::secondary_button(ui, "작업 중인 작품 보기", &pal)
                                                        .clicked()
                                                    {
                                                        jump = Some(GuideJump::Side(SideSel::Project(pid)));
                                                    }
                                                }
                                                if widgets::secondary_button(ui, "새 작품 만들기…", &pal).clicked()
                                                {
                                                    jump = Some(GuideJump::NewProject);
                                                }
                                            }
                                        }
                                    }
                                });
                            }
                        });
                },
            );

            ui.add_space(12.0);
            // Footer: toggle initial-screen guide bar + step navigation.
            ui.horizontal(|ui| {
                widgets::switch(ui, &mut show_bar, "초기화면에 셀렉 순서 가이드 표시", &pal);
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    ui.spacing_mut().item_spacing.x = 8.0;
                    if self.guide_step + 1 < GUIDE_STEPS.len() {
                        if widgets::primary_button(ui, "다음 ›", &pal, true).clicked() {
                            self.guide_step += 1;
                        }
                    } else if widgets::primary_button(ui, "완료", &pal, true).clicked() {
                        close = true;
                    }
                    if self.guide_step > 0 && widgets::secondary_button(ui, "‹ 이전", &pal).clicked() {
                        self.guide_step -= 1;
                    }
                    if self.guide_step + 1 < GUIDE_STEPS.len() && widgets::secondary_button(ui, "닫기", &pal).clicked()
                    {
                        close = true;
                    }
                });
            });
        });

        if show_bar != self.cfg.show_cull_guide {
            self.cfg.show_cull_guide = show_bar;
            self.cfg.save();
        }
        if resp.should_close() || close {
            self.guide_open = false;
        }
        if let Some(j) = jump {
            self.guide_open = false;
            match j {
                GuideJump::Side(sel) => self.select_side(sel),
                GuideJump::NewProject => {
                    self.project_dialog = Some(ProjectDialog::New { name: String::new(), themes: String::new() });
                }
                GuideJump::PickImport => self.pick_import_folder(),
            }
        }
    }
}

enum GuideJump {
    Side(SideSel),
    NewProject,
    PickImport,
}

fn draw_step_card(
    ui: &mut Ui,
    rect: Rect,
    idx: usize,
    step: &GuideStep,
    pal: &Palette,
    compact: bool,
    id_salt: impl std::hash::Hash + std::fmt::Debug,
) -> egui::Response {
    let resp = ui.interact(rect, ui.scope_id().with(id_salt), Sense::click());
    let p = ui.painter();
    let tint = step_color(idx, pal);
    let bg = if resp.hovered() { pal.control_sel } else { pal.content_bg };
    let stroke = if resp.hovered() { Stroke::new(1.2, pal.accent) } else { Stroke::new(1.0, pal.separator) };
    p.rect(rect, 10.0, bg, stroke, StrokeKind::Inside);

    let pad = if compact { 9.0 } else { 11.0 };
    let bc = pos2(rect.left() + pad + 8.0, rect.top() + pad + 8.0);
    p.circle_filled(bc, 8.5, tint);
    p.text(bc, Align2::CENTER_CENTER, step.num, bold(10.0), Color32::WHITE);
    paint_keycap(p, pos2(rect.right() - pad, bc.y), step.key_badge, pal, Some(tint));

    let text_w = (rect.width() - pad * 2.0).max(40.0);
    let mut tjob = egui::text::LayoutJob::simple_singleline(step.short_title.to_owned(), bold(12.0), pal.text);
    tjob.wrap = egui::text::TextWrapping::truncate_at_width(text_w);
    let tg = p.layout_job(tjob);
    let ty = bc.y + 13.0;
    p.galley(pos2(rect.left() + pad, ty), tg, pal.text);

    let desc_y = ty + 16.0;
    let desc_max_h = (rect.bottom() - pad - desc_y).max(12.0);
    let djob = egui::text::LayoutJob::simple(step.card_desc.to_owned(), font(10.5), pal.text2, text_w);
    let dg = p.layout_job(djob);
    let clip = Rect::from_min_size(pos2(rect.left() + pad, desc_y), vec2(text_w, desc_max_h));
    p.with_clip_rect(clip).galley(pos2(rect.left() + pad, desc_y), dg, pal.text2);

    resp.on_hover_text(format!("{}단계 · {} ({})\n클릭하여 자세히 보기", step.num, step.title, step.key_badge))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn suggested_step_follows_four_stage_culling_order() {
        // Empty library -> Step 1 (B-cut reject).
        assert_eq!(GuideProgress::default().suggested_step(), 0);

        // Fresh import before B-cut analysis finishes -> still Step 1 (B-cut reject).
        let p0 = GuideProgress { total: 50, open: 50, ..Default::default() };
        assert_eq!(p0.suggested_step(), 0);

        // Fresh import with B-cut candidates -> Step 1 (B-cut reject).
        let p1 = GuideProgress { total: 100, candidates: 20, open: 100, ..Default::default() };
        assert_eq!(p1.suggested_step(), 0);
        assert!(!p1.step_done(0));

        // After rejecting B-cuts -> Step 2 (Pick usable photos).
        let p2 = GuideProgress { total: 100, candidates: 5, rejected: 15, open: 85, ..Default::default() };
        assert_eq!(p2.suggested_step(), 1);
        assert!(p2.step_done(0));
        assert!(!p2.step_done(1));

        // After picking usable photos -> Step 3 (Rate picked photos).
        let p3 = GuideProgress { total: 100, rejected: 15, picked: 25, open: 60, ..Default::default() };
        assert_eq!(p3.suggested_step(), 2);
        assert!(p3.step_done(1));
        assert!(!p3.step_done(2));

        // After rating -> Step 4 (Create album / project and organise).
        let p4 = GuideProgress { total: 100, rejected: 15, picked: 25, rated: 12, open: 60, ..Default::default() };
        assert_eq!(p4.suggested_step(), 3);
        assert!(p4.step_done(2));
        assert!(!p4.step_done(3));

        // After organising into a project -> Step 4 marked done.
        let p5 = GuideProgress {
            total: 100,
            rejected: 15,
            picked: 25,
            rated: 12,
            projects: 1,
            in_projects: 8,
            open: 60,
            ..Default::default()
        };
        assert!(p5.step_done(3));
        assert_eq!(p5.step_status(0).as_deref(), Some("거절 15장"));
        assert_eq!(p5.step_status(1).as_deref(), Some("픽 25장"));
        assert_eq!(p5.step_status(2).as_deref(), Some("별점 12장"));
        assert_eq!(p5.step_status(3).as_deref(), Some("정리 8장"));
    }
}
