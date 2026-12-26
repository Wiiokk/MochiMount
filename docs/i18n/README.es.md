<p align="center">
  <img src="../images/icon.png" width="96" height="96" alt="">
</p>
<h1 align="center">MochiMount</h1>
<p align="center"><strong>Tus archivos de 123Pan directamente en el Finder.</strong></p>
<p align="center">
  <a href="https://github.com/Wiiokk/MochiMount/releases/tag/v1.0">Descargar v1.0</a> ·
  <a href="../v1.0.md">Notas de la versión</a> ·
  <a href="../../CHANGELOG.md">Historial</a> ·
  <a href="../../LICENSE">MIT</a>
</p>

[English](../../README.md) · [简体中文](README.zh-Hans.md) · [繁體中文](README.zh-Hant.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · [Deutsch](README.de.md) · [Français](README.fr.md) · **Español** · [Português (Brasil)](README.pt-BR.md)

Abre archivos de la nube con tus apps habituales del Mac. Guarda un proyecto entero en el portátil antes de salir de viaje. Después de subir un archivo importante, puedes volver a leerlo desde 123Pan y comprobar que su contenido coincide con el original.

MochiMount integra **123Pan (123云盘)** en el Finder mediante WebDAV y el framework File Provider de Apple. Hay una sola ubicación en la barra lateral. Los archivos se descargan cuando los necesitas y puedes seguir las transferencias desde la barra de menús. Funciona de forma nativa en **Mac con chip de Apple y macOS 14 o posterior**, sin Rosetta, controladores del núcleo ni servicios adicionales del sistema.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="../images/v1/es-dark.png">
  <img src="../images/v1/es-light.png" width="960" alt="Ejemplo de MochiMount con un vídeo en proceso de subida, dos descargas completadas y el uso del almacenamiento local">
</picture>

## Empieza con una carpeta pequeña

1. Descarga `MochiMount-v1.0-arm64.zip` y `SHA256SUMS.txt` desde la [página de la versión 1.0](https://github.com/Wiiokk/MochiMount/releases/tag/v1.0) en la misma carpeta. En Terminal, entra en esa carpeta, ejecuta el siguiente comando y comprueba que el resultado sea `OK`.

   ```sh
   shasum -a 256 -c SHA256SUMS.txt
   ```

2. Descomprime el archivo, mueve la app a `/Applications` o `~/Applications` y ábrela. **La compilación tiene firma local y carece de notarización de Apple.** macOS puede bloquearla. Si dudas de la procedencia, conserva los ajustes de seguridad y revisa el código antes de compilarlo.
3. En **Conexiones**, selecciona **Obtener contraseña de app**. En la [página de WebDAV de 123Pan](https://www.123pan.com/thirdPartyMount/?source_page=tool), concede solo los permisos necesarios para la carpeta de prueba. Introduce la cuenta y la **contraseña de aplicación** que aparecen allí. La dirección predeterminada es `https://webdav.123pan.cn/webdav`. La contraseña se guarda en el llavero de inicio de sesión.
4. Elige **Probar y guardar** y después **Mi unidad** → **Activar ubicación en Finder**. Si el Finder te lo pide, activa la extensión. Abre **123云盘** en la barra lateral y prueba a copiar un archivo pequeño. Para subir archivos necesitas permiso de escritura.

Al actualizar, espera a que terminen las transferencias del Finder y de la app. Cierra la versión anterior y sustitúyela en el mismo sitio. Conserva la ubicación del Finder y el llavero. Si debes volver a identificarte, selecciona **Misma carpeta** solo después de confirmar que coinciden tanto la cuenta como la carpeta autorizada. En caso de duda, cancela.

## Trabajar en el Finder

| Objetivo | Pasos |
| --- | --- |
| Trabajar sin conexión | Haz clic en un archivo con la tecla Control pulsada. Elige **Mantener descargado** o **Conservar hasta una fecha…** y espera a que termine la descarga. **Dejar de conservar descargado** restablece la gestión normal de la caché. |
| Liberar espacio | Usa **Retirar copias locales de Finder** o la opción de eliminar la descarga del Finder. Consulta las subidas recientes en **Almacenamiento local**. De forma predeterminada, la app solicita liberar las descargas temporales tras 24 horas sin uso. macOS decide cuándo hacerlo. |
| Comprobar un proyecto | Abre **Transferencias** → **Lotes de subida**. Al subir el proyecto, conserva el listado de origen con **Guardar SHA-256 local** y ejecuta **Verificar lote**. |
| Evitar cambios accidentales | Empieza con **Modo de solo lectura**. Para las carpetas con permiso de escritura puedes elegir **Proteger contra eliminación (7 días)**. Los elementos protegidos aparecen en **Eliminados recientes** y ocupan espacio en la nube. |
| Iniciar en segundo plano | En **Ajustes**, activa **Abrir MochiMount al iniciar sesión** y **Ocultar la ventana al iniciar sesión**. La opción **Activar la ubicación de Finder al abrir MochiMount** se configura por separado. |

**Al borrar un archivo también puedes eliminarlo de la nube y de otros dispositivos.** Para recuperar espacio local, elimina solo la descarga. Al arrastrar un archivo a otro volumen puedes crear una copia mientras el original sigue sincronizándose. Mantén una copia de seguridad independiente de tus archivos importantes.

## ¿Ha llegado el archivo?

- **Una cola vacía** indica que no había tareas pendientes conocidas en la última comprobación. El Finder puede tener cambios pendientes en ambas direcciones.
- **Tamaño correcto al subir** indica que el servidor confirmó el número de bytes esperado al subir el archivo. **Volver a comprobar la nube** actualiza los metadatos.
- **Verificar copia en la nube** vuelve a descargar todo el archivo. Si su SHA-256 coincide con el del original, se puede mostrar **Contenido verificado**. Si falta el valor inicial, compara manualmente el resultado con el original. Verificar un archivo de 1 GB requiere descargar aproximadamente 1 GB adicional.

Si se interrumpe la conexión, conserva el archivo de origen. La app permite reanudar las descargas cuando el servidor confirma la versión y el intervalo de bytes. Al reintentar una subida se envía de nuevo todo el archivo. El Finder gestiona sus propias transferencias. Comprueba el destino antes de volver a intentarlo.

## Novedades de la versión 1.0

Si «Acerca de MochiMount» aún indica la compilación 41, instala el ZIP actual. Si se confirma que el otro extremo cerró la conexión segura sin avisar, la app repite la comprobación de solo lectura tras una pausa. Los problemas de certificado y los fallos TLS de origen desconocido aún requieren revisión.

En la **compilación 42**, **Problemas de sinc.** distingue entre la cola actual del Finder, los elementos que requieren revisión y el historial. Si la comprobación queda incompleta, el estado sigue pendiente y se revisa de nuevo automáticamente. Los vínculos de carpetas antiguas solo se reparan cuando coinciden sus identificadores. Tras comprobar origen y destino, **Limpiar** archiva el problema seleccionado y los reintentos anteriores que correspondan. Una escritura rechazada sigue constando como tal.

La app, la barra de menús, las acciones del Finder y los avisos siguen las preferencias de idioma de macOS. Las nueve opciones anteriores incluyen chino simplificado y tradicional. El inglés es el idioma de reserva. La ubicación del Finder siempre se llama **123云盘**.

## Compilar desde el código fuente

Usa un Mac con chip de Apple, una versión reciente de las herramientas de Swift, el SDK de macOS y Python 3.

```sh
git clone https://github.com/Wiiokk/MochiMount.git
cd MochiMount
git switch --detach v1.0
bash Scripts/test.sh
bash Scripts/test-localizations.sh
bash Scripts/build-app.sh
```

La app está en `dist/v1.0/MochiMount.app`. Abre este paquete para probar la integración con el Finder. El ejecutable de Swift por sí solo carece de la extensión y de los recursos de idioma.

MochiMount es un proyecto independiente. Necesitas acceso WebDAV de 123Pan. El proveedor gestiona la disponibilidad del servicio y los permisos. La licencia MIT permite modificar el software y usarlo comercialmente siempre que se conserven los avisos de autoría y de permiso.

[Contribuir](../../CONTRIBUTING.md) · [Seguridad](../../SECURITY.md) · [Licencia MIT](../../LICENSE)
