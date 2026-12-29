# Python tests and the simulated drive

The Python tests check a copy of the reroute threshold curve and minute floor from `Steddi/Services/RerouteEngine.swift`. The copy leaves out two of the app's rules: a percentage saving must be at least 90 seconds, and nothing is suggested in the last 3 minutes. `SteddiTests/RerouteEngineTests.swift` tests the engine the app runs.

| File | Purpose |
|------|---------|
| `reroute_engine.py` | The Python copy |
| `test_reroute_engine.py` | The threshold and its edge cases |
| `test_carplay_state.py` | The savings CarPlay shows |
| `sim/drive.sh` | A simulated drive, see [docs/SETUP.md](../docs/SETUP.md) |

```bash
python3 -m pytest tests -v
```
