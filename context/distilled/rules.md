# Code Rules (MANDATORY)

## Style
- Type hints on ALL function parameters and returns
- Docstrings on public functions (one line unless complex)
- `snake_case` functions/variables, `PascalCase` classes, `UPPER_CASE` constants

## Structure
- Imports: stdlib -> third-party -> local (blank line between groups)
- No circular imports (use TYPE_CHECKING block if needed)
- One class per file for models, group related utilities

## Error Handling
- Never bare `except:` -- always specify exception type
- Log errors with context: `logger.error(f"Failed to {action}: {e}")`
- Raise domain exceptions, not generic Exception

## Forbidden
- No `print()` -- use `logging`
- No mutable default arguments
- No `from module import *`
- No global mutable state
