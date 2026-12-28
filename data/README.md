# Sample data

The walkthrough loads four files from this folder with psql's `\copy`: three in `sql/02_load.sql`
and one in `sql/08_identifiers.sql`. They are not stored in git because of their size.

| File | Format | Rows | Loads into |
|---|---|---|---|
| `stage_product.copy` | PostgreSQL text COPY | 553,911 | `stage_product`: one row per catalog product |
| `stage_judgment.copy` | PostgreSQL text COPY | 539 | `stage_judgment`: human relevance labels for 141 queries |
| `stage_embedding.bin` | PostgreSQL binary COPY | 554,052 | `stage_embedding`: 553,911 product and 141 query vectors |
| `identifier_queries.copy` | PostgreSQL text COPY | 200 | `identifier_queries` (`sql/08`): model numbers with their query vectors |

The download location will be added here when the blog post is published. Put the four files in
this folder, then check them against `MANIFEST.json` before loading:

```bash
cd data
jq -r '.files[] | "\(.sha256)  \(.name)"' MANIFEST.json | sha256sum -c -   # Linux
jq -r '.files[] | "\(.sha256)  \(.name)"' MANIFEST.json | shasum -a 256 -c - # macOS
```

## How the files were prepared

- **Products and judgments** are joined by Amazon Standard Identification Number (ASIN).
- **Example search** for Steps 4 and 5 is not in these files. It ships in
  `sql/04a_example_query.sql`.
- **Part numbers** are the first 200 products, ordered by `md5(parent_asin)`, whose
  "Item model number" has 5 to 20 characters, no spaces, and both letters and digits.

## Sources and attribution

- **Products.** 553,911 listings from the Electronics, Office Products, and Home and Kitchen
  categories of [Amazon Reviews 2023](https://amazon-reviews-2023.github.io/), published by the
  McAuley Lab at UC San Diego. Product names and trademarks belong to their owners. Cite:
  Yupeng Hou, Jiacheng Li, Zhankui He, An Yan, Xiusi Chen, and Julian McAuley. 2024. *Bridging
  Language and Items for Retrieval and Recommendation.* arXiv:2403.03952.
- **Judged queries.** 141 shopping queries and 539 labels from the
  [Shopping Queries Dataset (ESCI)](https://github.com/amazon-science/esci-data), Apache
  License 2.0. Labels are matched to catalog products by ASIN. This is a custom cross-dataset
  evaluation, not the official ESCI benchmark. Cite: Chandan K. Reddy, Lluís Màrquez, Fran Valero,
  Nikhil Rao, Hugo Zaragoza, Sambaran Bandyopadhyay, Arnab Biswas, Anlu Xing, and Karthik
  Subbian. 2022. *Shopping Queries Dataset: A Large-Scale ESCI Benchmark for Improving Product
  Search.* arXiv:2206.06588.
- **Embeddings.** 1,024-dimensional vectors from Cohere Embed v4 on Amazon Bedrock
  (`us.cohere.embed-v4:0`): `input_type` `search_document` for products and `search_query` for
  the judged queries and the example search in `sql/04a_example_query.sql`. Use the same model, dimensions and input types for any new text you search.
