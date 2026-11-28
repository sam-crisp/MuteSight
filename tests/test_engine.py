from mutesight.engine import DecisionEngine, EngineConfig, combine_votes
from mutesight.types import Verdict, Vote

AD = Vote("t", Verdict.AD, 0.9)
PROG = Vote("t", Verdict.PROGRAM, 0.9)


def feed(engine, votes, start, end, step=0.2, dark=False):
    t, changes = start, []
    while t < end - 1e-9:
        d = engine.update(votes, t, dark=dark)
        if d.changed:
            changes.append((round(t, 2), d.state))
        t += step
    return changes


def test_tie_goes_to_program():
    assert combine_votes([Vote("a", Verdict.AD, 0.8), Vote("b", Verdict.PROGRAM, 0.8)]) == Verdict.PROGRAM


def test_dark_is_unknown():
    assert combine_votes([AD], dark=True) == Verdict.UNKNOWN


def test_mute_needs_sustained_evidence():
    e = DecisionEngine(EngineConfig(mute_after_s=1.5, unmute_after_s=0.5))
    feed(e, [PROG], 0, 5)
    # 1 second of ad then back: no mute
    assert feed(e, [AD], 5, 6) == []
    assert feed(e, [PROG], 6, 7) == []
    changes = feed(e, [AD], 7, 10)
    assert changes and changes[0][1] == Verdict.AD and 8.4 <= changes[0][0] <= 8.8


def test_fast_unmute():
    e = DecisionEngine(EngineConfig(mute_after_s=1.0, unmute_after_s=0.4))
    feed(e, [AD], 0, 3)
    assert e.state == Verdict.AD
    changes = feed(e, [PROG], 3, 4)
    assert changes[0] == (3.4, Verdict.PROGRAM)


def test_unknown_frames_do_not_reset_pending():
    e = DecisionEngine(EngineConfig(mute_after_s=1.0))
    feed(e, [PROG], 0, 1)
    feed(e, [AD], 1, 1.6)
    feed(e, [], 1.6, 1.8)  # no votes -> UNKNOWN
    changes = feed(e, [AD], 1.8, 2.4)
    assert changes and changes[0][1] == Verdict.AD


def test_max_mute_safety_and_cooldown():
    e = DecisionEngine(EngineConfig(mute_after_s=1.0, max_mute_s=10, cooldown_after_forced_unmute_s=30))
    changes = feed(e, [AD], 0, 45, step=0.5)
    states = [s for _, s in changes]
    assert states[:2] == [Verdict.AD, Verdict.PROGRAM]
    forced_at = changes[1][0]
    assert 10 <= forced_at <= 12
    # re-mute only after cooldown
    assert changes[2][0] >= forced_at + 30
