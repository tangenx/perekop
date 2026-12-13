## Perekop v1.2.1

### Исправления

- Исправлены скачки Uptime и Memory в Dashboard (а также выбор PID в `xray_watchdog`): `pidof xray | awk '{print $1}'` заменён на `pgrep -f "xray run" | head -n 1`, чтобы метрики всегда читались у демона `xray run`, а не у короткоживущих CLI-вызовов `xray api statsquery` (которые опрашиваются каждые 1.5 сек). Добавлены проверки непустых `VmRSS` и `jiffies` при чтении `/proc/$pid`
