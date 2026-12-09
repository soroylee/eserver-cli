# vhost.sh

在 macOS 上配合 EServer 管理本地 WordPress 站点。脚本做四件事：备份、还原、安装、删除。

```bash
chmod +x vhost.sh
./vhost.sh
```

## 下载 WordPress 程序放到项目里面

从 [wordpress.org](https://wordpress.org/download/) 下载安装包，解压前的 zip 放到脚本同一目录，文件名必须是 `wordpress.zip`。安装网站时脚本会解压这个包。

WP-CLI 放到同一目录，文件名是 `wpcli`。可以从 [wp-cli.org](https://wp-cli.org/) 下载 phar，保存为 `wpcli`。

本地 HTTPS 证书放在 `ssl/`：

- `ssl/cert.pem`
- `ssl/cert.key`

备份目录 `sitebackup/` 仓库里是空的，zip 会写到这里，不会提交。

## 目录结构

```text
.
├── vhost.sh
├── nginx-vhost.conf
├── readme.md
├── wordpress.zip         # 自行下载，不提交
├── wpcli                 # 自行下载，不提交
├── ssl/                  # 本地证书，不提交
│   ├── cert.pem
│   └── cert.key
└── sitebackup/           # 备份输出，不提交
    └── 域名_日期_时间.zip
```

安装出来的网站不在这个项目里，而在 `NGINX_VHOST_ROOT` 下。Nginx 配置写到 `NGINX_VHOST_CONFIG_DIR`，文件名是 `域名.conf`。模板里的网站根目录是占位符 `vhost_root_template`，安装时会换成 `NGINX_VHOST_ROOT`。

## 按本机修改

打开 `vhost.sh` 顶部：

- `PHP_BIN`：PHP 所在目录
- `NGINX_BIN`：Nginx 命令目录
- `MYSQL_BIN_DIR`：MySQL 命令目录
- `MYSQL_USER`、`MYSQL_USER_PASS`：数据库账号。仓库里的密码是空的，填上之后不要把真实密码提交上去
- `NGINX_VHOST_ROOT`：网站根目录
- `NGINX_VHOST_CONFIG_DIR`：Nginx 虚拟主机配置目录

域名里的点和横线会变成下划线作为库名。`demo.wp2.dev` 对应数据库 `demo_wp2_dev`。

## 菜单

1. 备份
2. 还原
3. 创建站点
4. 删除网站
0. 退出

备份、还原、删除会先列出网站根目录下的站点，再选择一个。

## 创建站点

输入域名后，脚本会：

1. 确认网站目录、Nginx 配置、数据库都不存在。
2. 解压 `wordpress.zip` 到网站目录。
3. 创建数据库，用 WP-CLI 生成 `wp-config.php`。
4. 在网站根目录写入 `.site`。
5. 按 `nginx-vhost.conf` 生成虚拟主机，执行 `nginx -t`。
6. 安装 WordPress。管理员是 `admin` / `admin`，站点地址是 `https://域名`。
7. 重新加载 EServer 已经在跑的 Nginx。

`.site` 记录域名、库名和表前缀。数据库账号用脚本里的 `MYSQL_USER`。模板里禁止浏览器直接访问 `.site`。

安装中途失败时，只删除这一次新建的网站目录、数据库和 Nginx 配置。

## 备份

可以输入文件名。直接回车则使用 `域名_日期_时间.zip`。同名文件需要确认才会覆盖。

每个 zip 里有：

- `files/`：网站目录，含隐藏文件
- `database.sql`：该库的完整导出，含删除并重建数据库的语句
- `manifest.txt`：版本、域名、路径、库名、表前缀、站点地址、备份时间

脚本先写临时 zip，检查通过后再换成正式文件。失败时已有的同名备份保持原样。备份不会修改网站本身。

## 还原

先选网站，再选一个 zip。清单里的域名必须就是这个网站。

输入 `yes` 之后，脚本用备份里的文件覆盖网站目录，再导入 `database.sql`。这份 SQL 会按里面的库名删掉并重建数据库。

还原失败或按 Ctrl+C 时只提示原因，不会自动改回去。文件已经覆盖、数据库还没导入完时，再用一份备份恢复。

旧备份里如果没有 `.site`，还原后会按清单补写一份。

## 删除

删除前会列出网站目录、Nginx 配置、清单域名相符的备份，以及 `.site` 里的数据库。

需要两次确认：先回答 `y`，再输入完整域名。两次都通过之前不会删除任何内容。

下面这些情况会停下来，什么都不删：

- 网站目录是符号链接，或解析后不在网站根目录下
- Nginx 配置是符号链接
- 另一个网站的 `.site` 使用同一个数据库
- 另一个 WordPress 目录没有可读的 `.site`，无法判断是不是共用数据库

删除顺序是网站目录、Nginx 配置、匹配的备份，最后才是数据库。完成后重新加载 Nginx。已经删掉的内容不能由脚本恢复。

## 中断

Ctrl+C 会停在当前步骤。

- 备份：网站和已有备份不变。
- 还原：开始覆盖之后只说明可能改到一半。
- 安装：清理这一次新建的资源。
- 删除：确认完成前什么都不删；已经删掉的不会恢复。
