# SteadyCam 17e

App de iPhone que compensa los fallos de vídeo del **iPhone 17e** frente al iPhone 17. El 17e no tiene la estabilización sensor-shift ni el Action Mode del 17.

## Qué hace (versión 1)

- **Cámara con estabilización:**
  - **Normal**: modo Cine.
  - **Extrema**: la estabilización extendida más fuerte que admita la cámara, parecida al Action Mode.
- **Calidad elegible:** 4K o HD, a 30 o 60 fps. Graba en HEVC SDR o, si lo activas en Ajustes, en HDR.
- **Modo acción:** exposición de 1/240 s como máximo para que el movimiento salga nítido. Necesita luz de día.
- **Controles:** pellizca para hacer zoom, toca para enfocar y mantén pulsado para bloquear el enfoque y la exposición.
- **Visor:** cuadrícula, nivel del horizonte, botón antes/después (mantenlo pulsado para ver la imagen sin estabilizar), y tiempo de grabación con espacio libre. Cada uno se activa o desactiva en Ajustes.
- **Audio:**
  - Estéreo.
  - Reducción de viento (con iOS 26 o posterior).
  - Micrófono externo USB-C o Bluetooth.
- **Mejorar vídeos del carrete:**
  - Estabilización por software.
  - Recortar la duración.
  - Procesar varios vídeos a la vez.
  - Comparar antes y después.
  - El vídeo mejorado se guarda como copia; el original no se toca.
- **Modo noche:** limita a 30 fps para dar más luz a cada fotograma, activa el refuerzo de poca luz si la cámara lo admite, y al guardar combina varios fotogramas para reducir el grano y aclara las sombras.
- **Desenfoque de fondo:** separa a la persona del fondo fotograma a fotograma y difumina el resto, como el modo Cine.
- **Selfie estabilizado:** la cámara frontal del 17e no estabiliza, así que SteadyCam lo hace por software y, si quieres, mantiene tu cara centrada, parecido a Center Stage. Usa el giroscopio para no confundirse si pasa gente por detrás.
- **Estabilización por software de los vídeos del carrete:** corrige el desplazamiento y también el giro.
- **Grabaciones a salvo:** si la app se cierra o falta el permiso de Fotos, el vídeo se recupera al volver a abrirla.
- **General:** pantalla de bienvenida, vibración al pulsar y pantalla siempre encendida.

## Cómo se compila (gratis, sin Mac)

Antes de compilar se ejecutan las pruebas de `Pruebas/` (estabilizador, giroscopio y modo noche).

Cada vez que se sube código a la rama `main`, GitHub Actions compila la app en un Mac de GitHub y publica `SteadyCam.ipa` en **Releases**, con la etiqueta `ultima`.

## Cómo instalarla en el iPhone desde Windows (gratis)

1. Instala **iTunes** desde la web de Apple. Usa la versión que se descarga de apple.com, no la de Microsoft Store.
2. Instala **Sideloadly** desde sideloadly.io.
3. Descarga `SteadyCam.ipa` de la sección *Releases* del repositorio.
4. Conecta el iPhone por cable y abre Sideloadly.
5. Arrastra el `.ipa` a Sideloadly, escribe tu Apple ID y pulsa **Start**. Tu Apple ID va solo en Sideloadly.
6. En el iPhone:
   - Ve a **Ajustes > General > VPN y gestión de dispositivos** y confía en tu Apple ID.
   - Activa **Ajustes > Privacidad y seguridad > Modo de desarrollador** y reinicia el iPhone.

Con un Apple ID gratuito la app caduca a los **7 días**. Para renovarla, repite el paso 5. Tus vídeos no se pierden.
