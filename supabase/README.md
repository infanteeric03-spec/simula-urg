# Cambios del servidor (Supabase)

Ya aplicados en el proyecto; se guardan aquí como registro, en orden.

1. `01_limites_por_ip.sql`: intentos de PIN y de invitación limitados por IP (antes un solo atacante podía bloquear al administrador).
2. `02_canales_privados.sql`: admisión de estudiantes en el servidor (`sala_join`, `sala_members`, `sala_admit`) y reglas de los canales privados de Realtime.
3. `03_subida_por_estudiante.sql`: cada estudiante escribe solo en su propio canal de subida (`psn:CÓDIGO:up:UID`). Además, la regla definitiva permite al estudiante leer su canal de subida (Realtime lo exige para unirse): ver la función `psn_rt_can` en el proyecto.
