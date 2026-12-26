<p align="center">
  <img src="../images/icon.png" width="96" height="96" alt="">
</p>
<h1 align="center">MochiMount</h1>
<p align="center"><strong>Seus arquivos do 123Pan direto no Finder.</strong></p>
<p align="center">
  <a href="https://github.com/Wiiokk/MochiMount/releases/tag/v1.0">Baixar a v1.0</a> ·
  <a href="../v1.0.md">Notas da versão</a> ·
  <a href="../../CHANGELOG.md">Histórico</a> ·
  <a href="../../LICENSE">MIT</a>
</p>

[English](../../README.md) · [简体中文](README.zh-Hans.md) · [繁體中文](README.zh-Hant.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · [Deutsch](README.de.md) · [Français](README.fr.md) · [Español](README.es.md) · **Português (Brasil)**

Abra um arquivo da nuvem no app que você já usa no Mac. Leve um projeto inteiro no notebook para trabalhar durante uma viagem. Depois de enviar um arquivo importante, você pode ler a cópia no 123Pan e comparar o conteúdo com o original.

O MochiMount usa WebDAV e o framework File Provider da Apple para integrar o **123Pan (123云盘)** ao Finder. Os arquivos aparecem em um único local na barra lateral e são baixados conforme a necessidade. Acompanhe as transferências pela barra de menus. O app roda nativamente em **Macs com Apple Silicon e macOS 14 ou posterior**, sem Rosetta, drivers de kernel ou serviços extras do sistema.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="../images/v1/pt-BR-dark.png">
  <img src="../images/v1/pt-BR-light.png" width="960" alt="Exemplo do MochiMount com o envio de um vídeo, dois downloads concluídos e o uso do armazenamento local">
</picture>

## Comece com uma pasta pequena

1. Baixe `MochiMount-v1.0-arm64.zip` e `SHA256SUMS.txt` da [página da versão 1.0](https://github.com/Wiiokk/MochiMount/releases/tag/v1.0) na mesma pasta. No Terminal, acesse essa pasta, execute o comando abaixo e veja se o resultado é `OK`.

   ```sh
   shasum -a 256 -c SHA256SUMS.txt
   ```

2. Descompacte o arquivo, mova o app para `/Applications` ou `~/Applications` e abra-o. **Esta compilação tem assinatura local e ainda não passou pela notarização da Apple.** O macOS pode bloquear a abertura. Se tiver dúvidas sobre a origem, mantenha os ajustes de segurança e analise o código antes de compilar o app.
3. Em **Conexões**, escolha **Obter Senha de App**. Na [página de WebDAV do 123Pan](https://www.123pan.com/thirdPartyMount/?source_page=tool), conceda somente as permissões necessárias para a pasta de teste. Informe a conta e a **senha de app** exibidas na página. O endereço padrão é `https://webdav.123pan.cn/webdav`. A senha fica nas Chaves de início de sessão.
4. Selecione **Testar e Salvar** e depois **Meu Disco** → **Ativar Local do Finder**. Ative a extensão se o Finder solicitar. Abra **123云盘** na barra lateral e teste a cópia de um arquivo pequeno. Para enviar arquivos é preciso ter permissão de gravação.

Ao atualizar, espere as transferências do Finder e do app terminarem. Encerre a versão anterior e substitua o app no mesmo local. Preserve o local do Finder e as Chaves. Se for necessário se autenticar de novo, selecione **Mesma Pasta** somente após confirmar a conta e a pasta autorizada. Em caso de dúvida, cancele.

## Usar o Finder

| Objetivo | Como fazer |
| --- | --- |
| Trabalhar offline | Clique no arquivo com a tecla Control pressionada. Escolha **Manter Baixado** ou **Manter até uma Data…** e aguarde o download antes de se desconectar. **Parar de Manter Baixado** restaura o gerenciamento normal do cache. |
| Liberar espaço | Use **Remover Cópias Locais do Finder** ou a opção de remover o download no Finder. Confira os envios recentes em **Armazenamento Local**. Por padrão, após 24 horas sem uso, o app solicita a liberação dos downloads temporários. O macOS decide quando liberar o espaço. |
| Conferir um projeto | Abra **Transferências** → **Lotes de Envio**. Ao enviar, guarde a lista dos arquivos de origem com **Salvar SHA-256 Local** e execute **Verificar Lote**. |
| Evitar alterações acidentais | Comece com **Modo Somente Leitura**. Em pastas com permissão de gravação, você pode selecionar **Ativar Proteção contra Exclusão (7 Dias)**. Os itens protegidos aparecem em **Apagados** e ocupam espaço na nuvem. |
| Iniciar em segundo plano | Em **Ajustes**, ative **Abrir MochiMount ao iniciar sessão** e **Ocultar janela ao iniciar sessão**. A opção **Ativar o local do Finder ao abrir MochiMount** é independente. |

**Apagar um arquivo também pode removê-lo da nuvem e de outros dispositivos.** Para liberar espaço local, remova apenas o download. Ao arrastar um arquivo para outro volume, você pode criar uma cópia enquanto o original continua sendo sincronizado. Mantenha um backup independente dos arquivos importantes.

## O envio deu certo?

- **Fila vazia** indica que a última consulta não encontrou tarefas pendentes conhecidas. O Finder pode ter alterações nas duas direções.
- **Tamanho confirmado no envio** indica que o servidor informou o número esperado de bytes no momento do envio. **Conferir Nuvem Novamente** atualiza os metadados.
- **Verificar Cópia na Nuvem** baixa o arquivo inteiro novamente. Se o SHA-256 corresponder ao do original, o app pode mostrar **Conteúdo verificado**. Se o valor inicial não tiver sido salvo, compare manualmente o resultado com o original. Para verificar um arquivo de 1 GB, conte com aproximadamente 1 GB a mais de download.

Se a conexão cair, guarde o original. O app pode retomar downloads quando o servidor confirma a versão e o intervalo de bytes. Uma nova tentativa de envio transmite o arquivo inteiro. O Finder controla as próprias transferências. Confira o destino antes de tentar de novo.

## Novidades da versão 1.0

Se “Sobre o MochiMount” ainda indicar a compilação 41, instale o ZIP atual. Ao confirmar que o outro lado encerrou a conexão segura sem aviso, o app repete a verificação somente de leitura após uma pausa. Problemas de certificado e falhas de TLS sem causa conhecida ainda exigem revisão.

Na **compilação 42**, **Pendências** mostra separadamente a fila atual do Finder, os itens que exigem atenção e o histórico. Uma consulta incompleta mantém o estado indefinido e é repetida automaticamente. Vínculos antigos de pastas só são reparados quando os identificadores coincidem. Depois de conferir a origem e o destino, use **Limpar** para arquivar o problema selecionado e as tentativas anteriores correspondentes. Uma gravação recusada continua registrada como tal.

O app, a barra de menus, as ações do Finder e os avisos seguem os idiomas preferidos do macOS. As nove opções acima incluem chinês simplificado e tradicional. Se nenhuma corresponder às preferências, o app usa inglês. O local no Finder mantém o nome **123云盘**.

## Compilar a partir do código-fonte

Use um Mac com Apple Silicon, ferramentas recentes do Swift, o SDK do macOS e o Python 3.

```sh
git clone https://github.com/Wiiokk/MochiMount.git
cd MochiMount
git switch --detach v1.0
bash Scripts/test.sh
bash Scripts/test-localizations.sh
bash Scripts/build-app.sh
```

O app fica em `dist/v1.0/MochiMount.app`. Para testar a integração com o Finder, abra esse pacote. O executável Swift sozinho não contém a extensão nem os recursos de idioma.

O MochiMount é um projeto independente. É preciso ter acesso ao WebDAV do 123Pan. O provedor controla as permissões e a disponibilidade do serviço. A licença MIT permite alterações e uso comercial desde que sejam mantidos os avisos de direitos autorais e de permissão.

[Como contribuir](../../CONTRIBUTING.md) · [Segurança](../../SECURITY.md) · [Licença MIT](../../LICENSE)
