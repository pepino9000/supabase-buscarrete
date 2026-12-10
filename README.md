# Buscarrete 🎉

Buscador de carretes (fiestas, tocatas, after office) en Santiago. Escribes lo que quieres como se lo dirías a un amigo, por ejemplo *"algo de reggaetón en Ñuñoa el sábado bajo 10 lucas"*, y la app lo convierte en filtros.

**Demo:** https://supabase-buscarrete.vercel.app

## Qué hace

- **Buscador en lenguaje natural:** reconoce comunas y barrios (Bellavista, Lastarria, Barrio Italia…), géneros con sinónimos (perreo → reggaetón, tecno → techno), fechas ("hoy", "mañana", "este finde", "el jueves", "20 de diciembre", "12/12") y precios ("gratis", "bajo 10 lucas", "hasta $8.000", "barato"). Muestra lo que entendió como etiquetas.
- **Filtros rápidos y selectores** por fecha, comuna, género y precio.
- **Vista lista y mapa** (Leaflet + OpenStreetMap).
- **Detalle del evento** con link a entradas y a Google Maps.
- **Login simulado y favoritos.**
- **Panel admin** (`#/admin`): crear, editar, publicar o despublicar y eliminar eventos, subir flyers a Supabase Storage y **autocompletar el formulario pegando el texto de un post** (fecha, hora, comuna, dirección, precios, géneros, link y edad). Los campos autocompletados quedan marcados en amarillo para revisarlos.
- Los eventos pasados se ocultan solos.

## Estructura

```
index.html   App completa (HTML + CSS + JS, sin build). Supabase JS y Leaflet desde CDN.
schema.sql   Tablas, triggers, RLS, bucket de flyers y 30 eventos de ejemplo.
README.md
```

Es un monolito estático: no hay backend propio. El navegador habla directo con Supabase (Postgres + Storage) usando la anon key.

## Modo demo

Si `index.html` todavía tiene los valores de ejemplo (`TU-PROYECTO` / `TU-ANON-KEY`), la app funciona en **modo demo**: usa los mismos 30 eventos del seed en memoria y los cambios del panel admin no se guardan. Sirve para mostrarla sin configurar nada.

## Conectar Supabase

1. Crea un proyecto en [supabase.com](https://supabase.com).
2. Abre **SQL Editor**, pega todo `schema.sql` y ejecútalo una vez. Crea las tablas, las políticas, el bucket `flyers` y 30 eventos con fechas relativas al día en que lo corres.
3. En **Project Settings → API** copia la *Project URL* y la *anon public key*.
4. Pégalas en `index.html`:
   ```js
   const SUPABASE_URL = 'https://xxxx.supabase.co'
   const SUPABASE_ANON_KEY = 'eyJ...'
   const ADMIN_EMAILS = ['tu@correo.cl']
   ```
5. Haz push a `main`. Vercel despliega solo.

La anon key es pública por diseño; en un proyecto con auth real, la seguridad la dan las políticas RLS.

## ⚠️ Login simulado (MOCK)

El login **no verifica nada**: escribes cualquier correo y entras. Si el correo está en `ADMIN_EMAILS` o empieza con `admin@`, entras como admin. La sesión y los favoritos se guardan en el navegador (`localStorage`).

Por lo mismo, las políticas RLS de `schema.sql` **dejan la escritura de eventos y la subida de flyers abiertas a la anon key**. Cualquiera que tenga la URL del proyecto podría crear, editar o borrar eventos. Sirve para desarrollo y demo, no para producción. Para cerrarlo:

1. Activar Supabase Auth (magic link o Google).
2. Crear una tabla `profiles` con `role` y un trigger que la llene al registrarse.
3. Reemplazar las políticas `*_mock` por "solo admin" (`auth.uid()` + rol) y mover los favoritos a una tabla con RLS por usuario.

## Desarrollo local

No hay build. Cualquier servidor estático sirve:

```bash
npx serve .
# o
python3 -m http.server 8000
```

## Modelo de datos

| Tabla | Para qué |
|---|---|
| `events` | Eventos. `status` (`draft`/`published`), `source` (`seed`, `admin`, `scraper:<sitio>`), `source_url` único, `dedupe_key` calculada (título normalizado + fecha + comuna) para evitar duplicados entre fuentes, `search_vector` en español sin tildes. |
| `scrape_runs` | Registro de cada corrida del scraper (lista para la siguiente fase). |
| `storage: flyers` | Imágenes de flyers, lectura pública. |

## Próximos pasos

- **Scrapers** de Ticketplus (por su sitemap) y Passline (páginas públicas de eventos): leer el JSON-LD `Event`, usar selectores HTML como respaldo, deduplicar por `source_url` y `dedupe_key`, y respetar robots.txt con un request cada 2-3 s. Correrlos a diario con GitHub Actions y la `service_role` key como secret del repo, nunca en el front.
- **IA real:** cambiar el parser de reglas del buscador y del autocompletado por un LLM detrás de una Supabase Edge Function (la API key queda en el servidor), con salida JSON validada y las reglas actuales como respaldo si el LLM falla.
- **Auth real** (ver la sección del login simulado).
