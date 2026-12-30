# Варіант 8
Форк: https://github.com/qazqa3451/cloudflare-gateway-block-ads
Робочий процес запускається двічі на добу (приблизно 60 разів у 30-денний місяць).
Для фактичної синхронізації налаштувати Cloudflare Zero Trust та GitHub Secrets: CLOUDFLARE_TOKEN, CLOUDFLARE_ACCOUNT_ID, TELEGRAM_TOKEN, TELEGRAM_TO, LAB_USER_EMAIL. Після цього викликати workflow з fault_test=true, перевірити повідомлення, далі fault_test=false.
Практична синхронізація обмежена 10 000 доменами (10 списків), включає doubleclick.net і застосовується лише до WARP-ідентичності LAB_USER_EMAIL. Розрахункова потреба 160 000 доменів описана у звіті. Скрипт перевіряє вільну квоту облікового запису.
