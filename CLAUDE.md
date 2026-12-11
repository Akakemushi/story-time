# CLAUDE.md

Story-Time is an English-learning Rails app. Users generate "choose your own adventure" stories with OpenAI: text comes from a chat model in JSON mode, and each segment gets an illustration from an OpenAI image model. Vocabulary is pitched at a CEFR level (B1, B2 or C1). Readers can click any word to look it up and save it as a flashcard. The app began as a Le Wagon Tokyo bootcamp project (2024).

## Stack

- Ruby 3.1.2, Rails 7.1, PostgreSQL (the `citext` extension is used for user name columns)
- Hotwire (Turbo + Stimulus) through **importmap**. There is no JS bundler; `package.json` exists only for `@rails/actioncable`.
- Bootstrap 5 + SCSS through sprockets/sassc, simple_form, font-awesome
- Devise for auth. `ApplicationController` calls `authenticate_user!` globally, and only `pages#home` skips it.
- Sidekiq + Redis is the ActiveJob adapter, set in `config/application.rb`.
- Action Cable runs on Redis and pushes job results to the browser.
- Active Storage uses **Cloudinary in development and production**, and local disk in test.
- ruby-openai 8.x

## Running locally

```bash
bundle install
bin/rails db:create db:schema:load db:seed   # the seed is REQUIRED: it creates the PromptTemplate that story creation needs
bin/rails server                             # web
bundle exec sidekiq -C config/sidekiq.yml    # worker, which must be running or stories never generate
redis-server                                 # needed for Sidekiq, Action Cable and the dev cache
```

`Procfile` defines `web` (puma) and `worker` (sidekiq). There is no `bin/dev`/foreman setup.

Env vars (`.env`, loaded by dotenv-rails in dev/test):
- `OPENAI_ACCESS_TOKEN`: the OpenAI client is only configured when this is set (`config/initializers/openai.rb`, 240s timeout)
- `CLOUDINARY_URL`: needed in development as well, because Active Storage points at Cloudinary there
- `REDIS_URL` / `REDISCLOUD_URL`: Sidekiq uses `REDISCLOUD_URL || REDIS_URL || redis://localhost:6379/1`. Action Cable uses `REDIS_URL` in dev and `REDISCLOUD_URL` in prod.

**Warning:** `db/seeds.rb` destroys every record in every model before reseeding. It creates three users with password `giraffe`, the PromptTemplate, and some sample stories.

Sidekiq web UI: `/sidekiq`, for admin users only (`users.admin = true`). Its **Cron** tab lists the recurring jobs and can trigger them on demand.

Recurring jobs use sidekiq-cron. They're defined in `config/schedule.yml`, which the Sidekiq worker loads automatically on startup, and time zones can be written in the cron line.

## Tests

```bash
bin/rails test
```

The tests under `test/` are only generator stubs: they are commented out or empty, and some point at classes that no longer exist (`libraries_controller`, `save_new_*_job`, `fake_job`). Treat the suite as having no real coverage, and check changes by running the app.

## Data model

- `User`: has many `stories` and `flashcards`, and has one attached `avatar`. Registration requires `first_name`, `last_name` and `username`; `username` is unique and may contain only alphanumerics, `_` and `-`. Extra Devise params are permitted in `ApplicationController`.
- `PromptTemplate`: holds the system prompt as a Ruby format string with `%{...}` placeholders. Story creation always uses **`PromptTemplate.last`**.
- `Story`: belongs to `user` and `prompt_template`, and stores `title`, `system_prompt` and `genre` (from the form; it picks the art style). `Story#art_genre` falls back to parsing the genre out of `system_prompt` for stories made before the column existed.
- `StorySegment`: one chat message in the conversation with the model. It has `role` (`system`/`assistant`/`user`), an integer `order`, and a `message`. **`default_scope` orders by `order` ascending.** It has one attached `photo`, plus `visual_notes` (jsonb, assistant segments only; see Visual continuity).
  - order 0: the `system` prompt
  - odd orders (1, 3, 5…): `assistant` segments, whose `message` is a JSON string `{"title"?, "segment", "paragraphs": [...], "choices": [a, b]}`
  - even orders (2, 4…): `user` segments, whose `message` is just `"1"` or `"2"`
  - A story is **finished** when its last assistant segment has no `choices` key (see `StoriesController#index`).
  - Use `safe_message` (parsed JSON, or the raw string if parsing fails) instead of calling `JSON.parse(message)` directly.
- `Flashcard`: belongs to `story_segment` and `user`, and stores `excerpt` (the word) and `answer` (the definition). `Flashcard.search` matches on story title, excerpt or created date.

## Story generation pipeline (the core of the app)

All OpenAI calls go through `app/services/openai_service.rb`:
- `#call`: first segment; sends `prompt` as a single system message
- `#add_segment_call`: continuation; `prompt` is the full messages array
- `.chat(messages, json:)`: general chat call (supports image parts for vision); with `json: true` it returns a parsed Hash
- `.generate_image(prompt)`: gpt-image model, 1024x1024 webp; returns **raw bytes** (gpt-image models only return base64; dall-e-3, which returned URLs, was shut down 2026-05-12)
- Model names come from `OPENAI_TEXT_MODEL` / `OPENAI_IMAGE_MODEL` (defaults: `gpt-6-luna`, `gpt-image-2.6-flare`), so when a model is retired the fix is `heroku config:set`. Check https://developers.openai.com/api/docs/deprecations first.
- The gpt-6 text models are **reasoning models**: they reject `temperature` and get `reasoning_effort` (`OPENAI_REASONING_EFFORT`, default `low`). Set it to an empty string for a non-reasoning model.
- Errors are raised as `OpenaiService::ApiError`.

**New story:**
1. `StoriesController#create` fills `PromptTemplate.last.prompt` with `%` interpolation from the form params (genre, length → 3/4/5, difficulty → B1/B2/C1, themes, plus `length_plus`, `length_minus` and similar). It creates an empty `Story`, enqueues `CreateNewStoryJob`, and redirects to `/loading_screens?story_id=`.
2. The loading screen subscribes to `StoryChannel` through the Stimulus `story_subscription_controller`.
3. `CreateNewStoryJob` calls GPT and checks the shape: it needs `title`, ≥2 `paragraphs` and exactly 2 `choices`. It then saves segment 0 (system) and segment 1 (assistant), with the image from `IllustrationService` (starting from empty notes) attached and its `visual_notes` saved. If image generation fails, the story is still saved without a picture. Finally it broadcasts `{action: 'redirect', path: story_path}`. After 3 failures it destroys the story and redirects to `new_story_path`.

**Continuation:**
1. `StorySegmentsController#show` checks whether the segment at `order + 2` already exists. If it doesn't and choices exist, it enqueues **two** `CreateNewSegmentJob`s at once, one for choice 1 and one for choice 2, so that both branches are generated ahead of time.
2. The view's choice buttons start out disabled. The `segment_subscription_controller` listens on `SegmentChannel` for the root segment.
3. Each job sends the whole conversation history plus the user's choice to GPT, illustrates it with `IllustrationService`, starting from the **root (parent) segment's** `visual_notes`, uploads the image as an unattached Active Storage blob (`StorySegment.upload_image_blob`, which returns a signed blob id; a failure here is non-fatal), and broadcasts `{action: 'segment_ready', user_choice, new_segment_hash}`. The hash includes `visual_notes`. It also writes the hash to `Rails.cache`, **but nothing reads that cache entry**.
4. The JS writes `new_segment_hash` into hidden fields `cache_id_1`/`cache_id_2`, and enables the buttons once both branches have arrived.
5. `StorySegmentsController#create` parses the posted hidden-field JSON, creates the `user` segment (order − 1) and the `assistant` segment, attaches the image blob through `attach_photo_blob(signed_id)`, and redirects to the new segment. The segment data therefore round-trips through the client DOM.

Retry logic in the jobs: `failed_tries` is a perform argument, and retries happen through `self.class.perform_now(..., failed_tries + 1)` with a cap of 3. A bad shape, `ApiError` or `JSON::ParserError` triggers a retry; a `Faraday::Error` gives up right away.

The blob for the branch the reader didn't choose is never attached. `PurgeUnusedSegmentImagesJob` runs daily at 04:00 JST and deletes unattached `segment-*` blobs older than 2 days from Cloudinary and the database. It deliberately ignores every other unattached blob, such as old `avatar.png` uploads. If a reader clicks a choice in a tab left open for more than 2 days, the blob is already gone, and the segment shows the fallback image.

## Visual continuity (`app/services/illustration_service.rb`)

This keeps characters, key items, places and art style the same from picture to picture.
- **Visual notes:** `{art_style, characters: [{name, age, gender, build, skin, hair, eyes, clothing, accessories, other_features}], items: [{name, description}], locations: [{name, description}]}`. The notes are stored **per assistant segment** as a snapshot, never per story. The two pre-generated branches each start from their parent's notes, so the branch nobody picks can't leak details into the story. The chosen branch's notes round-trip through the hidden form field with the rest of the segment data.
- **Art style:** set once, from `ART_STYLES[genre]`, the first time notes are created. After that it never changes.
- **Per segment:**
  1. One JSON call returns `note_changes` (only what the passage adds or explicitly changes) and the `image_prompt`, which is written from the notes.
  2. Generate the image.
  3. A vision call (`gpt-6-luna`, `detail: "low"`) looks at the image and reports details the notes are missing, such as the clothing the image model invented.
- **Merging is done in Ruby (`merge_changes`), never by the model.** Entries match by name, case-insensitive, and are never removed. Text changes may overwrite a value; vision changes only fill blanks. Placeholder values like "unknown" are dropped.
- **Notes rules (`WHAT_BELONGS_IN_NOTES`):** lasting appearance only, never pose, position or action, and only items and places likely to come back. If poses start appearing in the notes, they will keep reappearing in later images, so tighten these rules.
- **Failures:** every step is non-fatal. A failed step falls back to the previous notes or a plain prompt.
- **Cost and speed:** about +8s and a fraction of a cent per segment compared with an image alone. Image models still mix up left and right, such as which arm is robotic.

## Other frontend pieces

- `word_lookup_controller.js`: when a reader clicks a word, it calls the free `api.dictionaryapi.dev` API and fills the flashcard modal (`story_segments/_modal`). The modal posts to `story_segments/:id/flashcards`.
- `next_paragraph_controller.js`: reveals paragraphs on a button click. Any keyup triggers `Turbo.visit(?paragraph=n+1)`.
- `parallax_controller.js`: background effect on `/main`.
- Styles live in `app/assets/stylesheets/components/` and `pages/`, and are imported through the `_index.scss` files.

## Conventions and quirks

- Jobs log with `puts "MMMMMMMM..."` banners. That is the existing debugging style; keep or strip it consistently.
- `config/routes.rb` contains leftover scaffold routes (`libraries/index`, `flashcards/index`, `stories/show`) and a `/test` route (`loading_screens#test`) that broadcasts to `Story.last`.
- Dead or unused code: `SearchController` (empty), `app/workers/my_worker.rb`, `StorySegmentsController#index` (no route), `FlashcardsController#show` (no route), and the `Story` attr_accessors.
- `StoriesController#index` runs one query per story to sort stories into completed and unfinished (an N+1 pattern).
- Sign-in and sign-up redirect to `/main`, and sign-out redirects to `/`.
