"""
Tests for the reroute suggestions CarPlay shows.

Run: python3 -m pytest tests/test_carplay_state.py -v
"""

import pytest

from reroute_engine import evaluate, scaled_threshold, RerouteDecision, RerouteReason


# ---------------------------------------------------------------------------
# Helper
# ---------------------------------------------------------------------------

def mins(m: float) -> float:
    """Convert minutes to seconds for readability."""
    return m * 60.0


# ===========================================================================
# CarPlay Reroute Suggestion Tests
# ===========================================================================

class TestCarPlayRerouteSuggestions:
    """Verify reroute decisions carry correct savings info for CarPlay display."""

    def test_suggestion_has_correct_savings_minutes(self):
        """When a reroute triggers, savingsMinutes should match the time delta."""
        result = evaluate(
            remaining_eta_seconds=mins(30),
            fallback_eta_seconds=mins(20),
            base_percentage=0.20,
        )
        assert result.should_reroute is True
        assert abs(result.savings_minutes - 10.0) < 0.01

    def test_suggestion_savings_percentage(self):
        """CarPlay alert shows percentage — verify it is computed correctly."""
        remaining = mins(40)
        fallback = mins(30)
        result = evaluate(
            remaining_eta_seconds=remaining,
            fallback_eta_seconds=fallback,
            base_percentage=0.20,
        )
        assert result.should_reroute is True
        expected_pct = (remaining - fallback) / remaining  # 0.25
        assert result.actual_percentage is not None
        assert abs(result.actual_percentage - expected_pct) < 0.001

    def test_no_suggestion_below_threshold(self):
        """When savings are too small, CarPlay should not show an alert."""
        result = evaluate(
            remaining_eta_seconds=mins(30),
            fallback_eta_seconds=mins(29),
            base_percentage=0.20,
        )
        assert result.should_reroute is False
        assert result.reason == RerouteReason.BELOW_THRESHOLD

    def test_hard_floor_suggestion_metadata(self):
        """When reroute triggers via hard floor, the decision carries floor info."""
        result = evaluate(
            remaining_eta_seconds=mins(120),
            fallback_eta_seconds=mins(109),
            base_percentage=0.20,
            hard_minute_floor=10,
        )
        assert result.should_reroute is True
        assert result.reason == RerouteReason.HARD_FLOOR_MET
        assert result.savings_minutes_detail is not None
        assert result.savings_minutes_detail >= 10.0
        assert result.floor_minutes == 10.0

    def test_percentage_suggestion_includes_threshold(self):
        """Percentage-based suggestions should include actual and threshold values."""
        result = evaluate(
            remaining_eta_seconds=mins(30),
            fallback_eta_seconds=mins(15),
            base_percentage=0.20,
        )
        assert result.should_reroute is True
        assert result.reason == RerouteReason.PERCENTAGE_THRESHOLD_MET
        assert result.actual_percentage is not None
        assert result.threshold_percentage is not None
        assert result.actual_percentage > result.threshold_percentage

    def test_short_drive_high_threshold(self):
        """Short drives require larger percentage savings for CarPlay alert."""
        # 5 min remaining, 20% savings → threshold is ~30%, should NOT trigger
        remaining = mins(5)
        fallback = remaining * 0.80
        result = evaluate(
            remaining_eta_seconds=remaining,
            fallback_eta_seconds=fallback,
            base_percentage=0.20,
        )
        assert result.should_reroute is False

    def test_long_drive_lower_threshold(self):
        """Long drives have a lower threshold — smaller percentage triggers alert."""
        # 90 min remaining, 12% savings → threshold ~10%, should trigger
        remaining = mins(90)
        fallback = remaining * 0.88
        result = evaluate(
            remaining_eta_seconds=remaining,
            fallback_eta_seconds=fallback,
            base_percentage=0.20,
        )
        assert result.should_reroute is True

    def test_savings_seconds_is_exact(self):
        """Verify the raw savings_seconds value is exactly the input delta."""
        remaining = mins(60)
        fallback = mins(50)
        result = evaluate(
            remaining_eta_seconds=remaining,
            fallback_eta_seconds=fallback,
            base_percentage=0.20,
        )
        assert result.savings_seconds == remaining - fallback
