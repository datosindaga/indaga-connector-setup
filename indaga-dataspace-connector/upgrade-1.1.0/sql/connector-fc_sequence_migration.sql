CREATE SEQUENCE IF NOT EXISTS connector.fc_asset_id_seq
START WITH 1
INCREMENT BY 1;

SELECT setval(
               'connector.fc_asset_id_seq',
               COALESCE(
                       (SELECT MAX(id) FROM connector.fc_asset),
                       0
               ) + 1,
               false
       );

CREATE SEQUENCE IF NOT EXISTS connector.fc_keyword_id_seq
START WITH 1
INCREMENT BY 1;

SELECT setval(
               'connector.fc_keyword_id_seq',
               COALESCE(
                       (SELECT MAX(id) FROM connector.fc_keyword),
                       0
               ) + 1,
               false
       );

CREATE SEQUENCE IF NOT EXISTS connector.fc_attribute_id_seq
START WITH 1
INCREMENT BY 1;

SELECT setval(
               'connector.fc_attribute_id_seq',
               COALESCE(
                       (SELECT MAX(id) FROM connector.fc_attribute),
                       0
               ) + 1,
               false
       );

CREATE SEQUENCE IF NOT EXISTS connector.fc_field_id_seq
START WITH 1
INCREMENT BY 1;

SELECT setval(
               'connector.fc_field_id_seq',
               COALESCE(
                       (SELECT MAX(id) FROM connector.fc_field),
                       0
               ) + 1,
               false
       );