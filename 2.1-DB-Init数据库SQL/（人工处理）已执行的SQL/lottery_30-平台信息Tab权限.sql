-- lottery_30-平台信息Tab权限.sql
-- 目标：配置管理 → 平台信息 的 3 个页内 Tab 做权限控制。
--   平台信息 Tab：业务维度，随页面授权（用户授权）。
--   解析方案 / 数据清洗 Tab：系统维度，需在「权限配置 → 系统授权」显式授予。
-- 幂等：菜单 ON DUPLICATE KEY UPDATE；业务 Tab 授权 INSERT IGNORE。
-- 注意：系统 Tab 不默认回填，避免普通管理员自动获得解析/清洗权限；超级管理员始终直通。

SET NAMES utf8mb4;
USE lottery;

INSERT INTO `conf_menu`
  (`code`, `parent_code`, `title`, `path`, `menu_type`, `menu_scope`, `sort_order`, `status`, `mobile_visible`)
VALUES
  ('config.platforms.info',  'config.platforms', '平台信息', NULL, 'tab', 'business', 10, 1, 1),
  ('config.platforms.parse', 'config.platforms', '解析方案', NULL, 'tab', 'system',   20, 1, 1),
  ('config.platforms.clean', 'config.platforms', '数据清洗', NULL, 'tab', 'system',   30, 1, 1)
ON DUPLICATE KEY UPDATE
  `parent_code`=VALUES(`parent_code`), `title`=VALUES(`title`), `path`=VALUES(`path`),
  `menu_type`=VALUES(`menu_type`), `menu_scope`=VALUES(`menu_scope`),
  `sort_order`=VALUES(`sort_order`), `status`=VALUES(`status`), `mobile_visible`=VALUES(`mobile_visible`);

-- 已手工配置过页面权限的用户：回填「平台信息」业务 Tab，避免升级后页面空白。
-- 未手工配置过的用户：管理员默认业务 Tab 自动包含；普通用户本来就没有该页面。
INSERT IGNORE INTO `conf_user_menu` (`user_id`, `menu_code`, `created_by`)
SELECT um.user_id, 'config.platforms.info', um.created_by
  FROM `conf_user_menu` um
 WHERE um.menu_code = 'config.platforms';

-- 解析方案 / 数据清洗：系统 Tab，不回填。
-- 需要的人由超管在「权限配置 → 系统授权 → 平台信息」中勾选，
-- 同时该用户仍需在「用户授权」中拥有 config.platforms 页面。