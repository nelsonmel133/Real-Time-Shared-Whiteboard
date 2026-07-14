# Real-Time Shared Whiteboard

Kotlin/Ktor WebSocket backend + Flutter frontend. See inline code comments for
a guided tour of Kotlin coroutines vs. Dart async/await.

## Run the backend

```bash
cd backend
./gradlew run
```

Server starts on `ws://localhost:8080/draw` (also `GET /` for a health check).

> No Gradle wrapper is committed here — run `gradle wrapper` once inside
> `backend/` (with any local Gradle install) to generate `gradlew` /
> `gradlew.bat`, or open the folder directly in IntelliJ IDEA, which will
> offer to do this for you automatically.

## Run the frontend

```bash
cd frontend
flutter pub get
flutter run
```

Update the `_wsUrl` constant in `lib/main.dart` if you're running on a
physical device (use your machine's LAN IP instead of `10.0.2.2`).
