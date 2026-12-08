# Shorts guardados

Los likes de un short viven en `public.idea_video_interactions` (`liked`, `liked_at`) y solo se escriben con la RPC `set_idea_like` (`security definer`, `auth.uid()`). La tabla tiene RLS de lectura propia y no tiene políticas de escritura: el cliente no puede insertar ni editar filas por REST. Guardar sigue ese mismo camino.

Esta migración **no está aplicada** en el proyecto de producción `xxzjuzuouobfzbezuwxs`. No hace falta ninguna variable de entorno nueva. La app ya usa `SUPABASE_URL` y `SUPABASE_ANON_KEY`.

## Qué hay que correr

En el SQL editor de Supabase del proyecto `xxzjuzuouobfzbezuwxs` (o con el CLI de Supabase apuntando a ese proyecto), ejecutar el archivo completo:

`supabase/migrations/20261208_idea_saves.sql`

El mismo archivo está en `gamalabs26/zapienz-app` en `supabase/migrations/20261208_idea_saves.sql`. Hay que correrlo **una vez**, antes de publicar la app: hasta entonces el botón Guardar se pinta y, si la RPC no existe, vuelve al estado anterior igual que un me gusta que no se pudo guardar.

El archivo hace esto:

1. Agrega `saved boolean not null default false` y `saved_at timestamptz` a `idea_video_interactions`.
2. Deja la política `"Users read own idea interactions"` (`select` para `authenticated` donde `auth.uid() = user_id`). No abre `insert`/`update`/`delete` directos.
3. Crea `set_idea_save(p_video_id uuid, p_saved boolean) returns boolean`, gemela de `set_idea_like`. Sin sesión lanza `not_authenticated` (`42501`). Si el short no está publicado, `idea_video_not_found` (`P0002`).
4. Recrea `get_idea_feed` con una columna **al final**: `saved boolean`. Las apps ya publicadas ignoran esa clave.
5. Actualiza `get_user_taste` para que un short guardado sume en `s_ideas`.
6. Crea `list_my_idea_videos(p_which text)` con `p_which` en `saved` o `liked`. Devuelve la misma forma que el feed, más `marked_at`, del más reciente al más antiguo. Sin sesión lanza `not_authenticated`.

`execute` de las RPC nuevas queda en `authenticated` y `service_role`, no en `anon`.

## Recomendaciones

Un guardado **sí** entra al perfil de gustos, más débil que un me gusta.

En `get_user_taste`, un me gusta suma 3 y un guardado suma 1.5. Ver el short completo suma 1 y "Ver el zap" suma 4 por toque (hasta 3). Guardar un libro ya suma +2 en el mismo perfil; un short guardado no puede quedar en cero o el botón nuevo no movería "Recomendados para ti". 1.5 queda entre verlo completo y el me gusta. Si además lo saltó (vio menos del 20 %, −2), el neto es casi cero. Me gusta y guardado se suman si los dos están activos (4.5 antes del decaimiento por antigüedad, que ahora también mira `saved_at`).

La app no cambia el peso de `s_ideas` (sigue en 0.5 en el cliente). Cuando la migración esté aplicada, las apps viejas y la nueva recogen la señal solas.

## Sesión cerrada

Igual que me gusta: la RPC exige `auth.uid()`. Si falla, el botón optimista vuelve atrás y no queda nada guardado en el aparato. La lista del perfil, si la lectura falla, dice que sin sesión el guardado no se conserva. Hoy la app pide cuenta antes de mostrar Ideas y Perfil; el botón no abre un camino distinto.

## Qué tiene que tener la app Flutter (`gamalabs26/zapienz-app`)

El build de `/app` de este repo sale de ese código. Si el nativo no lleva los mismos cambios, la web y el teléfono no comparten el guardado.

- Migración de arriba, sin aplicarla dos veces.
- `IdeaVideo.saved` (falso si el JSON no trae la clave).
- `IdeaFeedService.setSave` → `set_idea_save`. `listMine` → `list_my_idea_videos`. Null si falla, como `setLike`.
- En el short, botón **Guardar** / **Quitar de guardados** justo debajo de me gusta. Icono bookmark, verde cuando está guardado.
- Perfil → sección **Ideas** → **Guardados**. Pantalla **Tus shorts** con filtros **Guardados** y **Me gustaron**, el más reciente primero. Al tocar uno se abre el reproductor de ese short (y se puede seguir con los demás de la lista).
- No hace falta otro peso en el cliente: el 1.5 ya va dentro de `s_ideas`.

## Comprobación local

`supabase/tests/idea_saves.sql` del repo de la app arma un Postgres vacío, aplica la migración y revisa orden, RLS (un usuario no lee ni inserta la fila de otro), el 4.5 de gusto y que sin sesión la RPC rechaza. No usa la base de producción.
