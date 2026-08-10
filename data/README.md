# 数据获取

数据集：**Brazilian E-Commerce Public Dataset by Olist**（Kaggle，CC BY-NC-SA 4.0）

<https://www.kaggle.com/datasets/olistbr/brazilian-ecommerce>

## 下载方式

方式一：网页手动下载后解压到本目录。

方式二：Kaggle CLI

```bash
pip install kaggle
# 把 kaggle.json 放到 ~/.kaggle/ 并 chmod 600
kaggle datasets download -d olistbr/brazilian-ecommerce -p . --unzip
```

## 期望的文件清单

解压后本目录应包含这 9 个文件（文件名必须一致，`01_load.sql` 按此名读取）：

```
olist_customers_dataset.csv
olist_geolocation_dataset.csv
olist_order_items_dataset.csv
olist_order_payments_dataset.csv
olist_order_reviews_dataset.csv
olist_orders_dataset.csv
olist_products_dataset.csv
olist_sellers_dataset.csv
product_category_name_translation.csv
```

校验：

```bash
ls *.csv | wc -l   # 应该是 9
```

## 注意

- CSV 里有带换行的评论文本字段，**必须**用 `COPY ... WITH (FORMAT csv)` 而不是 `\copy` 逐行解析，否则 `olist_order_reviews_dataset.csv` 会导入失败。
- 本目录的 CSV 已在 `.gitignore` 中排除，不要提交到仓库（数据集有 NC 许可，且体积较大）。
