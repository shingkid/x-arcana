# Voice recognition

The iPhone uses Apple's `SFSpeechRecognizer` with the `en-US` locale.
The app supplies spell phrases as `contextualStrings` hints.
It does not select a named model or require recognition to run on the device.

## Read the phone feedback

Touch the controller or confirm setup to enable speech recognition.
**Voice listening** means the recognizer is running.
**Heard** shows the latest transcript, including partial results.
The phone keeps at most the last 160 characters and marks omitted text with an ellipsis.
**Last matched** shows the last command emitted by the parser.
It remains visible when later speech does not produce a new command.
This label confirms recognition, not a successful cast.
The separate cast status reports the Mac's acceptance or rejection.
Nyan still requires 20 defeats per use and 80 MP.

The display does not save transcripts or send them to the Mac.
Apple's existing speech service behavior still applies.
Transcripts clear when the controller session stops.

## Match incantations

Canonical spell phrases match complete words, ignoring case and intervening punctuation.
Nyan accepts `nyan`, `nyan nyan`, and `nyan cat` in partial or final results.
Final results also accept the bounded transcription variants `neon` and `knee on`.
A partial transcript can accept these variants after 700 milliseconds without a new recognition update.
This delay is an application heuristic, not a guarantee that the speaker has finished.
Bare variants must occupy the entire transcript.
An explicit `summon` prefix also works after earlier speech.
A `cast` prefix retains its existing role as a wand selector.
These variants are synthetic examples, not confirmed outputs from the player's microphone.
Ordinary phrases such as `neon lights` do not invoke Nyan.
Short weapon commands retain their existing exact matching.

Pending variant matching is cancelled when recognition stops or receives a new result.
Audio timestamps suppress repeated commands when partial results change spelling or extend a phrase.
A later utterance with a new audio timestamp can invoke the spell again, subject to the Mac's gameplay checks.

## Compare other recognizers

The following options were researched on 25 November 2026.
They have not been installed or benchmarked for this game.

| Option | Fit | Main constraint |
| --- | --- | --- |
| [Apple custom language model](https://developer.apple.com/videos/play/wwdc2023/10101/) | Add weighted spell phrases and explicit pronunciations to the existing recognizer. | Requires iOS 17 or later, on-device recognition, and model preparation. |
| [sherpa-onnx keyword spotting](https://k2-fsa.github.io/sherpa/onnx/kws/index.html) | Detect a small allowed vocabulary locally instead of transcribing general speech. | Tune missed detections and accidental triggers. Test the iPhone integration. |
| [WhisperKit](https://github.com/argmaxinc/argmax-oss-swift) | Swift and Core ML integration for local iPhone or Mac transcription. | Model downloads, memory use, and recognition time need device measurements. |
| [whisper.cpp](https://github.com/ggml-org/whisper.cpp) | Local Mac and iPhone examples, including streaming and voice commands. | More integration work. Examples do not establish game latency or spell accuracy. |
| [OpenAI realtime transcription](https://developers.openai.com/api/docs/guides/realtime-transcription) | Stream transcript updates through the API with vocabulary hints. | Needs network access, credentials, and client-side turn handling for `gpt-live-transcribe`. |

An OpenAI integration would use the API rather than consumer ChatGPT Voice.
Keep spell dispatch deterministic after transcription.
A conversational assistant is not required to map an utterance to a spell.

Start with the transcript display to collect actual failure examples.
Then compare Apple's custom pronunciations with a keyword spotter or local Whisper.
Use the same recordings for each candidate, including silence, conversation, game audio, all spells, and several pronunciations.
Measure correct spells, missed spells, accidental casts, and the interval from speech completion to dispatch.
Do not rank latency or claim improved microphone accuracy from parser tests alone.
