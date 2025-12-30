# API Endpoint Pattern

```python
from fastapi import APIRouter, HTTPException, Depends
from typing import Annotated

router = APIRouter(prefix="/entities", tags=["entities"])

@router.get("/{entity_id}")
async def get_entity(
    entity_id: str,
    service: Annotated[EntityService, Depends(get_entity_service)],
) -> EntityResponse:
    """Fetch entity by ID."""
    entity = await service.get(entity_id)
    if not entity:
        raise HTTPException(status_code=404, detail=f"Entity {entity_id} not found")
    return EntityResponse.from_entity(entity)
```
