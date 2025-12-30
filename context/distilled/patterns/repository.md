# Repository Pattern

```python
from typing import Protocol, TypeVar
from abc import abstractmethod

T = TypeVar("T")

class Repository(Protocol[T]):
    @abstractmethod
    async def get(self, id: str) -> T | None: ...

    @abstractmethod
    async def save(self, entity: T) -> T: ...

    @abstractmethod
    async def delete(self, id: str) -> bool: ...

class SQLRepository(Repository[T]):
    def __init__(self, session: AsyncSession, model_class: type[T]):
        self._session = session
        self._model = model_class
```
