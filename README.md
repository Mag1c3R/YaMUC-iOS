# YaMUC для iPhone

**YaMUC** — клиент Яндекс Музыки для iPhone со встроенной антицензурой. Обычное приложение, как оригинальное, но заблокированные треки в нём играют. Версия для Android — [Mag1c3R/YaMUC](https://github.com/Mag1c3R/YaMUC).

<p>
  <img src="docs/home.png" width="200" alt="Главная: чарт, «Мне нравится», «Скачанные», «База мода»">
  <img src="docs/player.png" width="200" alt="Плеер: «Текст», «Очередь», «Скачать»">
  <img src="docs/search.png" width="200" alt="Поиск: треки из базы с пометкой UNC">
  <img src="docs/settings.png" width="200" alt="Настройки: антицензура, база, качество звука">
</p>

## Что умеет

- **Вся музыка Яндекса:** главная с чартом, поиск, альбомы, артисты, плейлисты, «Мне нравится», коллекция.
- **Антицензура:** заблокированные треки не серые, играют целиком и с полными названиями; поиск находит то, что Яндекс из него убрал.
- **«Моя волна»** с подмешанными восстановленными треками.
- **Плеер** в стиле Apple Music: сворачивается в мини-плеер, текст песни в такт музыке, очередь, скачивание в один тап, экран блокировки и «Пункт управления».
- **История поиска:** трек, включённый из поиска, остаётся во вкладке «Поиск».
- **Эквалайзер** с пресетами и **виджет** на экран «Домой».
- **Качество звука** отдельно для прослушивания и для скачивания.
- **«Скачанные»** играют без интернета.
- **Обновления:** приложение показывает новую версию из релизов этого репозитория.

## Установка

YaMUC нет в App Store, поэтому `.ipa` ставится через [AltStore](https://altstore.io), [SideStore](https://sidestore.io) или [Sideloadly](https://sideloadly.io) — они подпишут файл вашим Apple ID.

1. Скачайте `YaMUC.ipa` из [последнего релиза](https://github.com/Mag1c3R/YaMUC-iOS/releases/latest).
2. Откройте его в AltStore / SideStore или перетащите в Sideloadly.
3. Войдите через Яндекс ID: Настройки → «Войти». Вход идёт на странице Яндекса, приложение хранит только выданный Яндексом токен и только на телефоне.

Нужен iOS 17 или новее. Без входа треки Яндекса играют 30 секунд, с подпиской Плюс — целиком. Восстановленные треки играют целиком всегда.

## Сборка

Xcode 26, схема `YaMUC`:

```bash
xcodebuild -project YaMUC.xcodeproj -scheme YaMUC -sdk iphoneos -configuration Release CODE_SIGNING_ALLOWED=NO build
```

## Авторы

- Создатель — Mag1c3R, обратная связь — Telegram [@Mag1c3R](https://t.me/Mag1c3R).
- База треков собрана на основе [FckCensorData](https://github.com/Hazzz895/FckCensorData) (Hazzz895) и [FkCensorData](https://github.com/fcensor-data/FkCensorData) (fcensor-data); индекс — [Mag1c3R/Yandex-Music-UnCensored-Data](https://github.com/Mag1c3R/Yandex-Music-UnCensored-Data).

## Лицензии

- Восстановление треков основано на [FckCensor](https://github.com/Hazzz895/FckCensor) — Copyright (c) Hazzz895, лицензия MIT.
- Тексты песен для треков из базы — [LRCLIB](https://lrclib.net).

Неофициальное приложение, не связано с Яндексом.
