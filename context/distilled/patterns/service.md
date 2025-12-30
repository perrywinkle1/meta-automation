# Service Pattern

```python
import logging

logger = logging.getLogger(__name__)

class EntityService:
    def __init__(self, repository: EntityRepository) -> None:
        self._repo = repository

    async def get(self, id: str) -> Entity | None:
        """Fetch entity, return None if not found."""
        return await self._repo.get(id)

    async def create(self, data: CreateEntityRequest) -> Entity:
        """Create and persist entity. Raises ValidationError if invalid."""
        entity = Entity(**data.model_dump())
        entity.validate()
        saved = await self._repo.save(entity)
        logger.info(f"Created entity {saved.id}")
        return saved
```
