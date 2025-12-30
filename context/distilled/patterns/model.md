# Model Pattern

```python
from dataclasses import dataclass, field
from datetime import datetime
from typing import Any

@dataclass(slots=True)
class EntityName:
    id: str
    created_at: datetime = field(default_factory=datetime.utcnow)

    def validate(self) -> None:
        """Raise ValueError with specific message if invalid."""
        if not self.id:
            raise ValueError("id cannot be empty")

    def to_dict(self) -> dict[str, Any]:
        """Return dict representation, exclude underscore fields."""
        return {k: v for k, v in self.__dict__.items() if not k.startswith("_")}
```
