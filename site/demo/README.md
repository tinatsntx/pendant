# Demo data

Two made-up days for trying the [Lifelog viewer](../lifelog/). **Everything here is fictional:** the people, what they say, the dates and the sound. None of it came from a real Pendant, person or account.

- `archive/` has the layout `api_export.py` writes, with real fingerprints, so the viewer checks it like any other export.
- `files.json` lists its files, because a browser can't list a folder on a website.
- `make_demo.py` wrote both. It needs only Python's standard library and always writes the same bytes. A test compares them.

To change the demo, edit the script and run it from the repository root:

```bash
python site/demo/make_demo.py
```

## The sound

There are no voices. Each line starts with a short soft tone, pitched for whoever is speaking, with silence between. The recordings are Ogg Opus, like real exports. Python can't encode Opus, so the script holds three 40-byte packets, made by encoding plain 400, 500 and 600 Hz sine waves with ffmpeg, and repeats them.

## The Private stretch

`lifelogs/2026-10-04/_complete.json` has a `withheld` list with the start and end of one Private stretch. The words were never written, so there is nothing to find in the files. No recording covers that time either.

`api_export.py` never writes `withheld`. It adds no Private markers of its own and saves the API's responses as received. It exists here to show how the viewer treats one: it withholds any conversation or recording that touches the stretch.
