# Getting the data

Dataset: **Brazilian E-Commerce Public Dataset by Olist** (Kaggle, CC BY-NC-SA 4.0)

<https://www.kaggle.com/datasets/olistbr/brazilian-ecommerce>

## How to download

Option 1: download from the web page and unzip into this directory.

Option 2: Kaggle CLI

```bash
pip install kaggle
# put kaggle.json in ~/.kaggle/ and chmod 600
kaggle datasets download -d olistbr/brazilian-ecommerce -p . --unzip
```

## Expected file list

After unzipping, this directory should contain these 9 files (names must match
exactly — `01_load.sql` reads them by name):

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

Check:

```bash
ls *.csv | wc -l   # should be 9
```

## Notes

- The CSVs contain review text with embedded newlines, so you **must** load with
  `COPY ... WITH (FORMAT csv)` rather than parsing line by line, or
  `olist_order_reviews_dataset.csv` will fail to import.
- The CSVs in this directory are excluded via `.gitignore` — do not commit them
  (the dataset has a non-commercial licence and is large).
