# ZaKray

ZaKray добавляет виртуальный монитор 1920 × 1080 к рабочему столу Mac и передаёт его по локальной сети в окно Windows. Окна и курсор переходят между дисплеями обычным перетаскиванием.

## Скачать тестовую версию

- [ZaKrayReceiver.exe для Windows 10/11 x64](https://github.com/megabars/zakray/releases/download/v0.1.0-alpha.1/ZaKrayReceiver.exe)
- [ZaKray для Mac с Apple Silicon, macOS 14 или новее (ZIP)](https://github.com/megabars/zakray/releases/download/v0.1.0-alpha.1/ZaKray-macOS-arm64.zip)

Инструкции и список файлов доступны на [странице релиза v0.1.0-alpha.1](https://github.com/megabars/zakray/releases/tag/v0.1.0-alpha.1).

## Запуск прототипа

1. На Mac распакуйте ZIP и откройте `ZaKray.app`.
2. На ПК с Windows 10 или 11 x64 и Microsoft Edge откройте `ZaKrayReceiver.exe` и нажмите «Ожидать подключения».
3. В ZaKray на Mac введите IPv4-адрес, показанный приёмником. Сверьте код и подтвердите соединение на обоих устройствах.
4. В настройках дисплеев macOS расположите ZaKray рядом со встроенным экраном. Перетащите окно через выбранную границу. Двойной щелчок по изображению на ПК включает полный экран, Esc возвращает оконный режим.

На Mac также доступен локальный предпросмотр виртуального дисплея. Оба режима используют системное разрешение на запись экрана. [Архитектура и сценарии проверки](DESIGN.md)

Для сборки из исходников на Mac установите Xcode Command Line Tools и выполните `./script/build_and_run.sh`. Приложение появится в `dist/ZaKray.app`. Команда для сборки приёмника приведена в [инструкции для Windows](DESIGN.md#запуск-сетевого-прототипа).
