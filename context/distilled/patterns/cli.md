# CLI Command Pattern

```python
import click
import asyncio

@click.command()
@click.argument("entity_id")
@click.option("--format", "-f", type=click.Choice(["json", "table"]), default="table")
@click.pass_context
def get_entity(ctx: click.Context, entity_id: str, format: str) -> None:
    """Fetch and display an entity."""
    service = ctx.obj["service"]

    try:
        entity = asyncio.run(service.get(entity_id))
        if not entity:
            raise click.ClickException(f"Entity {entity_id} not found")
        click.echo(format_output(entity, format))
    except ServiceError as e:
        raise click.ClickException(str(e))
```
