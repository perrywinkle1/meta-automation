# Test Pattern

```python
import pytest
from unittest.mock import AsyncMock

class TestEntityService:
    @pytest.fixture
    def mock_repo(self) -> AsyncMock:
        return AsyncMock(spec=EntityRepository)

    @pytest.fixture
    def service(self, mock_repo: AsyncMock) -> EntityService:
        return EntityService(repository=mock_repo)

    async def test_get_returns_entity_when_exists(
        self, service: EntityService, mock_repo: AsyncMock
    ) -> None:
        mock_repo.get.return_value = Entity(id="123")
        result = await service.get("123")
        assert result.id == "123"
        mock_repo.get.assert_called_once_with("123")
```
