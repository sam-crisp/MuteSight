from mutesight.engine import BreakModel, DecisionEngine, EngineConfig, combine_votes
from mutesight.types import Verdict, Vote

AD = Vote("t", Verdict.AD, 0.9)
PROG = Vote("t", Verdict.PROGRAM, 0.8)
BADGE = Vote("badge", Verdict.AD, 0.97, "Ad", instant=True)
LOGO_STRONG = Vote("logo", Verdict.PROGRAM, 0.95, "logo", instant=True)


def feed(engine, votes, start, end, step=0.2, luma=100.0):
    t, changes = start, []
    while t < end - 1e-9:
        d = engine.update(votes, round(t, 3), luma=luma)
        if d.changed:
            changes.append((round(t, 2), d.state, d.reason))
        t += step
    return changes


def cfg(**kw):
    base = dict(mute_after_s=1.5, unmute_after_s=0.4, prior_segment_s=10_000)  # break never due unless set
    base.update(kw)
    return EngineConfig(**base)


def test_tie_goes_to_program():
    assert combine_votes([Vote("a", Verdict.AD, 0.8), Vote("b", Verdict.PROGRAM, 0.8)]) == Verdict.PROGRAM


def test_dark_frame_ignores_no_logo_but_keeps_badge():
    assert combine_votes([AD], dark=True) == Verdict.UNKNOWN
    assert combine_votes([BADGE], dark=True) == Verdict.AD


def test_mute_needs_sustained_evidence():
    e = DecisionEngine(cfg())
    feed(e, [PROG], 0, 5)
    assert feed(e, [AD], 5, 6) == []
    assert feed(e, [PROG], 6, 7) == []
    changes = feed(e, [AD], 7, 10)
    assert changes and changes[0][1] == Verdict.AD and 8.4 <= changes[0][0] <= 8.8


def test_badge_mutes_on_the_same_frame():
    e = DecisionEngine(cfg())
    feed(e, [PROG], 0, 5)
    assert feed(e, [BADGE], 5, 5.2)[0][:2] == (5.0, Verdict.AD)


def test_strong_logo_unmutes_on_the_same_frame():
    e = DecisionEngine(cfg())
    feed(e, [AD], 0, 3)
    assert feed(e, [LOGO_STRONG], 3, 3.2)[0][:2] == (3.0, Verdict.PROGRAM)


def test_countdown_unmutes_at_zero_only_for_last_ad():
    e = DecisionEngine(cfg())
    feed(e, [PROG], 0, 1)
    v1 = Vote("ocr", Verdict.AD, 0.95, "Ad 1 of 2 0:05", instant=True, remaining_s=5, final=False, observed_at=1.0)
    feed(e, [v1], 1, 1.2)
    assert e.state == Verdict.AD
    assert feed(e, [], 1.2, 8) == []           # not final: wait for evidence
    v2 = Vote("ocr", Verdict.AD, 0.95, "Ad 2 of 2 0:03", instant=True, remaining_s=3, final=True, observed_at=8.0)
    feed(e, [v2], 8, 8.2)
    changes = feed(e, [], 8.2, 12, step=0.05)
    assert changes and changes[0][1] == Verdict.PROGRAM and "countdown" in changes[0][2]
    assert 10.85 <= changes[0][0] <= 10.95    # 8 + 3 - 0.1 lead


def fade(engine, votes, start, from_luma=100, to_luma=0, dur=1.0, step=1 / 15):
    t, changes = start, []
    n = int(dur / step)
    for i in range(n):
        luma = from_luma + (to_luma - from_luma) * i / n
        d = engine.update(votes, t, luma=luma)
        if d.changed:
            changes.append((round(t, 3), d.state, d.reason))
        t += step
    return changes


def test_fade_to_black_mutes_when_break_is_due():
    e = DecisionEngine(cfg(prior_segment_s=60, min_segment_s=10, due_fraction=0.7))
    feed(e, [PROG], 0, 50)
    changes = fade(e, [Vote("logo", Verdict.PROGRAM, 0.8, "fading")], 50)  # logo dimming with the picture
    assert changes and changes[0][1] == Verdict.AD and "predicted" in changes[0][2]
    assert changes[0][0] < 50.35  # ~4 frames into the fade, long before it's black


def test_fade_does_not_mute_when_break_not_due():
    e = DecisionEngine(cfg(prior_segment_s=60, min_segment_s=10, due_fraction=0.7))
    feed(e, [PROG], 0, 20)
    assert fade(e, [PROG], 20) == []


def test_scene_fade_with_logo_still_on_screen_does_not_mute():
    e = DecisionEngine(cfg(prior_segment_s=60, min_segment_s=10))
    feed(e, [PROG], 0, 50)
    assert fade(e, [LOGO_STRONG], 50) == []


def test_break_model_learns_cadence():
    m = BreakModel(EngineConfig(min_break_s=10, min_segment_s=5, due_fraction=0.5, prior_segment_s=999))
    m.session_start = 0
    m.on_mute(100); m.on_unmute(130)    # first break: no segment yet
    m.on_mute(230); m.on_unmute(260)    # segment 100s
    m.on_mute(262); m.on_unmute(264)    # 2s false alarm: ignored
    assert m.segments == [100] and len(m.breaks) == 2
    assert m.is_due(260 + 50) and not m.is_due(260 + 40)


def test_max_mute_safety_and_cooldown():
    e = DecisionEngine(cfg(mute_after_s=1.0, max_mute_s=10, cooldown_after_forced_unmute_s=30))
    changes = feed(e, [AD], 0, 45, step=0.5)
    states = [s for _, s, _ in changes]
    assert states[:2] == [Verdict.AD, Verdict.PROGRAM]
    forced_at = changes[1][0]
    assert 10 <= forced_at <= 12
    assert changes[2][0] >= forced_at + 30
