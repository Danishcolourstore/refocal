# Foundation checkpoint 1 (experimental)
This branch is based on grains-access-control; the previous APK/branches are untouched. 
- Native JPEG 95–100 uses 4:4:4. Codec tests read the actual sampling factors.
- Retouch no longer inserts a generative-media marker. 
- A neutral native PNG proxy retains ICC and applies orientation, and retouch preview uses the same native C++ function as export. Reduced-size rendering still approximates scale-dependent effects: exact 100% crop parity and improved grain are NOT complete.
- No new AI models. Existing model-pack UI and inherited code have not yet been fully removed. Do not distribute commercially before removal and licensing review.
- CI must pass the codec test before Android compilation and signing. APK archive excludes signing key. Production WordPress stays unchanged. Actual access approval and real photo device tests are pending.
- Colour-management transforms, no-op original-copy privacy policy, colour benchmarks, true native-resolution zoom, and protected-skin masks remain unimplemented. Do not treat this as a release.
