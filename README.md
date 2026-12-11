# BUSCARRETE 🪩

**Busca carrete, no excusas.** Planes para salir, de a dos, en grupo o para ir a eventos. Eliges un plan, te sumas a los motivados y cuando se junta la gente se desbloquea el grupo. Sin presión y sin quedar como el único que se anotó.

Hecho para la hackatón de Supabase · Postgres + Realtime.

**Demo:** https://supabase-buscarrete.vercel.app

## Cómo funciona

| | |
|---|---|
| **Grupal** | Cada plan tiene un mínimo de personas. Cuando se completa, se revela el link del grupo de WhatsApp a los motivados. Antes de eso solo se ve el conteo, nunca quién se anotó. |
| **De a dos** | Te postulas y quien creó el plan elige a su compañía. El contacto solo se comparte cuando hay match. |
| **Swipe** | Pasas los planes uno por uno: a la derecha si te tinca, a la izquierda si pasas (también con ← →). Sumarse no te compromete: puedes salirte. |
| **Eventos masivos** | Conciertos, festivales, hackatones, anime expo, partidos y stand-up, para que nadie vaya solo. |
| **Etiquetas** | Eliges qué tipo de carretero eres ("Activador de pasos prohibidos", "El último en irse"…). Te las validan quienes compartieron contigo un plan desbloqueado. Los votos solo suman, nunca restan. |
| **Niveles y premios** | Con 3, 8 y 16 votos en una etiqueta llegas a Nv.1 (descuento en locales partner), Nv.2 (entrada o ronda gratis) y Nv.3 (acceso VIP). |
| **Ranking** | Los carreteros con más votos. |
| **Proyector** (`#/proyector`) | Pantalla 16:9 para el escenario con los planes más cerca de desbloquearse, un QR para entrar a la app y un feed en vivo. |

## Rutas

`#/` landing · `#/planes` · `#/ranking` · `#/perfil` (etiquetas y premios) · `#/proyector`

## Estructura

```
index.html   App completa (HTML + CSS + JS, sin build). Supabase JS y QR desde CDN.
schema.sql   Tablas, reglas (triggers), RLS, Realtime y datos de ejemplo.
README.md
```

Es un monolito estático, sin backend propio. El navegador habla directo con Supabase, y **las reglas del juego viven en Postgres**:

- `on_plan_created`: quien crea el plan cuenta como el primer motivado.
- `on_member_change`: desbloquea un plan grupal cuando llega al mínimo, y uno de a dos cuando quien lo creó elige compañía.
- `before_member_update`: solo se puede elegir a un postulante, y solo uno por plan.
- `on_tag_vote`: avisa cuando alguien sube a Nv.1, 2 o 3.
- Cada evento queda en `activity`, que el proyector escucha por **Realtime**.

## Modo demo

Con los valores de ejemplo en `index.html` (`TU-PROYECTO` / `TU-ANON-KEY`), la app corre en **modo demo**: los datos viven en el `localStorage` del navegador con las mismas reglas, y las pestañas abiertas se sincronizan. En el proyector, unos bots se suman a planes y votan para que el feed se mueva. Si al entrar pones el apodo de alguien de ejemplo (`cami`, `pancha`, `mati`…), entras como esa persona.

## Entrar: Anonymous Sign-ins

No hay correo ni contraseña. Al tocar **BUSCAR CARRETE**, la app pide un apodo (y, si quieres, un contacto) y llama a `supabase.auth.signInAnonymously()`. Cada visitante queda con un `auth.uid()` real, y la sesión se guarda en su navegador, así que al volver sigue siendo la misma persona. Si cierra sesión, esa cuenta anónima se pierde, y la app lo advierte antes.

Con eso la **RLS es real** (ver `schema.sql`):

| Dato | Quién lo ve o lo cambia |
|---|---|
| Planes y conteos | Todos los ven. Los conteos y el desbloqueo solo los cambian los triggers. |
| Quién se anotó (`plan_members`) | Cada uno ve lo suyo. Quien creó el plan ve a todos, y los de adentro se ven entre ellos solo cuando el plan se desbloquea. |
| Link de WhatsApp (`plan_links`) | Quien creó el plan, y los motivados una vez desbloqueado. |
| Contacto (`contacts`) | Su dueño, y la otra persona solo si hubo match de a dos. |
| Elegir en un plan de a dos | Solo quien lo creó, y una sola vez. |
| Votos de etiquetas | Solo a quien compartió contigo un plan desbloqueado. Nunca se borran. |

Como Realtime respeta la RLS, los conteos van en `plans`. Así todos ven el progreso en vivo sin ver quién se anotó.

## Conectar Supabase

1. Crea un proyecto en [supabase.com](https://supabase.com).
2. **Authentication → Sign In / Providers**: activa **Allow anonymous sign-ins**.
3. **Authentication → Rate Limits**: sube el límite de *anonymous sign-ins*. Por defecto son 30 por hora por IP, y en la hackatón todos entran desde el mismo wifi escaneando el QR. Con 300 alcanza para una sala.
4. **SQL Editor**: pega todo `schema.sql` y ejecútalo una vez. Crea las tablas, reglas, RLS, Realtime y 12 perfiles de ejemplo con 9 planes.
5. **Project Settings → API**: copia la *Project URL* y la *anon public key* y pégalas en `index.html`:
   ```js
   const SUPABASE_URL = 'https://xxxx.supabase.co'
   const SUPABASE_ANON_KEY = 'eyJ...'
   ```
6. Haz push a `main`. Vercel despliega solo.

Los perfiles de ejemplo no tienen cuenta (no se puede entrar como ellos en la versión conectada): son los otros carreteros con los que interactúas.

Supabase no borra las cuentas anónimas solo. Para limpiar después del evento:
```sql
delete from auth.users where is_anonymous and created_at < now() - interval '30 days';
```

## Desarrollo local

```bash
npx serve .
# o
python3 -m http.server 8000
```
