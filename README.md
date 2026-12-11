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

Con los valores de ejemplo en `index.html` (`TU-PROYECTO` / `TU-ANON-KEY`), la app corre en **modo demo**: los datos viven en el `localStorage` del navegador con las mismas reglas, y las pestañas abiertas se sincronizan. En el proyector, unos bots se suman a planes y votan para que el feed se mueva. Para entrar como usuario de ejemplo usa `cami@demo.cl`, `pancha@demo.cl`, `mati@demo.cl`, etc. Para volver a los datos iniciales, borra el `localStorage` del sitio.

## Conectar Supabase

1. Crea un proyecto en [supabase.com](https://supabase.com).
2. En **SQL Editor**, pega todo `schema.sql` y ejecútalo una vez. Crea las tablas, las reglas, la publicación de Realtime y 12 usuarios con 9 planes de ejemplo.
3. En **Project Settings → API**, copia la *Project URL* y la *anon public key* y pégalas en `index.html`:
   ```js
   const SUPABASE_URL = 'https://xxxx.supabase.co'
   const SUPABASE_ANON_KEY = 'eyJ...'
   ```
4. Haz push a `main`. Vercel despliega solo.

Los usuarios de ejemplo entran con `<apodo>@demo.cl` (por ejemplo `cami@demo.cl`).

## ⚠️ Login simulado (MOCK)

El login no verifica nada: pones un correo y entras. Si es tu primera vez, eliges un apodo. Del correo solo se guarda un hash SHA-256, nunca el correo en sí.

Por lo mismo, las políticas RLS dejan **todo legible y escribible con la anon key**, incluidos los links de WhatsApp y los contactos. Las reglas de visibilidad (quién ve el link o el contacto) se aplican en la interfaz, no en la base. Sirve para la demo, no para producción.

### Pasar a producción

1. Activar Supabase Auth (magic link o Google) y usar `auth.uid()` como `profiles.id`.
2. Cambiar las políticas `mock_all` por reglas reales: cada uno edita solo lo suyo, solo quien creó un plan de a dos elige compañía, y solo se vota a quien compartió un plan desbloqueado contigo.
3. Mover `whatsapp_link` y `contacto` detrás de vistas o funciones `security definer` que solo los entreguen a los miembros de un plan desbloqueado o a quienes hicieron match.

## Desarrollo local

```bash
npx serve .
# o
python3 -m http.server 8000
```
